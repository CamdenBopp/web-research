// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import CLibXML2
import Foundation

/// Swift wrapper over libxml2's HTML document, mirroring the API surface of
/// PHP's DOMDocument (which is also backed by libxml2). Ported FiveFilters
/// code maps nearly 1:1 onto this class.
public final class HTMLDocument {
    /// One-time libxml2 global setup: init parser, silence error output
    /// (invalid XPath in site-config files must not spam stderr).
    private static let libxmlSetup: Void = {
        xmlInitParser()
        xmlSetStructuredErrorFunc(nil) { _, _ in }
    }()

    let docPtr: xmlDocPtr

    /// Unlinked node roots we own. Freed on deinit unless re-linked into the tree.
    var orphans: Set<UnsafeMutableRawPointer> = []

    init(docPtr: xmlDocPtr) {
        _ = HTMLDocument.libxmlSetup
        self.docPtr = docPtr
    }

    /// Create an empty HTML document (like `new DOMDocument()`).
    public convenience init() {
        _ = HTMLDocument.libxmlSetup
        let doc = htmlNewDoc(nil, nil)!
        self.init(docPtr: doc)
    }

    deinit {
        for raw in orphans {
            let node = raw.assumingMemoryBound(to: xmlNode.self)
            if node.pointee.parent == nil {
                xmlFreeNode(node)
            }
        }
        xmlFreeDoc(docPtr)
    }

    static var parseOptions: Int32 {
        Int32(HTML_PARSE_RECOVER.rawValue
            | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue
            | HTML_PARSE_NONET.rawValue)
    }

    /// Parse an HTML string (assumed UTF-8) into a document.
    /// Equivalent to `$dom->loadHTML($html)` with a forced UTF-8 charset.
    public static func parse(html: String, url: String? = nil) -> HTMLDocument {
        _ = HTMLDocument.libxmlSetup
        var input = html
        if input.isEmpty { input = "<html></html>" }
        let bytes = Array(input.utf8)
        let doc: xmlDocPtr? = bytes.withUnsafeBufferPointer { buf in
            buf.baseAddress!.withMemoryRebound(to: CChar.self, capacity: buf.count) { p in
                htmlReadMemory(p, Int32(buf.count), url, "utf-8", parseOptions)
            }
        }
        return HTMLDocument(docPtr: doc ?? htmlNewDoc(nil, nil)!)
    }

    // MARK: - Orphan bookkeeping

    func markOrphan(_ p: xmlNodePtr) {
        orphans.insert(UnsafeMutableRawPointer(p))
    }

    func clearOrphan(_ p: xmlNodePtr) {
        orphans.remove(UnsafeMutableRawPointer(p))
    }

    // MARK: - Tree access

    /// The root element (usually `<html>`), like DOMDocument::documentElement.
    public var documentElement: XMLElement? {
        guard let root = xmlDocGetRootElement(docPtr) else { return nil }
        return XMLNode.wrap(root, document: self) as? XMLElement
    }

    /// First `<body>` element, if any.
    public var body: XMLElement? {
        getElementsByTagName("body").first
    }

    public var childNodes: [XMLNode] {
        var result: [XMLNode] = []
        var cur = docPtr.pointee.children
        while let c = cur {
            result.append(XMLNode.wrap(c, document: self))
            cur = c.pointee.next
        }
        return result
    }

    // MARK: - Node creation

    /// Like DOMDocument::createElement. Optional raw text content.
    public func createElement(_ name: String, _ text: String? = nil) -> XMLElement {
        let node = xmlNewDocRawNode(docPtr, nil, Array(name.utf8) + [0], text.map { Array($0.utf8) + [0] })!
        markOrphan(node)
        return XMLNode.wrap(node, document: self) as! XMLElement
    }

    public func createTextNode(_ text: String) -> XMLNode {
        let node = xmlNewDocText(docPtr, Array(text.utf8) + [0])!
        markOrphan(node)
        return XMLNode.wrap(node, document: self)
    }

    public func createComment(_ text: String) -> XMLNode {
        let node = xmlNewDocComment(docPtr, Array(text.utf8) + [0])!
        markOrphan(node)
        return XMLNode.wrap(node, document: self)
    }

    /// Like DOMDocument::importNode — copies a node (from any document) so it
    /// can be inserted into this one.
    public func importNode(_ node: XMLNode, deep: Bool = true) -> XMLNode? {
        guard let copy = xmlDocCopyNode(node.ptr, docPtr, deep ? 1 : 2) else { return nil }
        markOrphan(copy)
        return XMLNode.wrap(copy, document: self)
    }

    /// Parse an HTML fragment and return copies of its top-level nodes,
    /// owned by this document (orphans until appended). This replaces the
    /// PHP `createDocumentFragment()` + `appendXML()` pattern.
    public func createFragment(html: String) -> [XMLNode] {
        let temp = HTMLDocument.parse(html: "<html><body>\(html)</body></html>")
        guard let body = temp.body else { return [] }
        var result: [XMLNode] = []
        for child in body.childNodes {
            if let copy = importNode(child, deep: true) {
                result.append(copy)
            }
        }
        return result
    }

    // MARK: - Search

    public func getElementsByTagName(_ name: String) -> [XMLElement] {
        guard let root = xmlDocGetRootElement(docPtr) else { return [] }
        var result: [XMLElement] = []
        XMLNode.collectElements(named: name, from: root, includeSelf: true, document: self, into: &result)
        return result
    }

    public func getElementById(_ id: String) -> XMLElement? {
        guard let root = xmlDocGetRootElement(docPtr) else { return nil }
        var stack: [xmlNodePtr] = [root]
        while let node = stack.popLast() {
            if node.pointee.type == XML_ELEMENT_NODE {
                if let prop = xmlGetProp(node, Array("id".utf8) + [0]) {
                    let value = String(cString: prop)
                    xmlFree(prop)
                    if value == id {
                        return XMLNode.wrap(node, document: self) as? XMLElement
                    }
                }
            }
            var child = node.pointee.children
            while let c = child {
                stack.append(c)
                child = c.pointee.next
            }
        }
        return nil
    }

    // MARK: - Serialization

    /// Like DOMDocument::saveHTML. With a node argument, serializes just that
    /// node; otherwise the whole document.
    public func saveHTML(node: XMLNode? = nil) -> String {
        if let node {
            let buf = xmlBufferCreate()!
            defer { xmlBufferFree(buf) }
            htmlNodeDump(buf, docPtr, node.ptr)
            guard let content = xmlBufferContent(buf) else { return "" }
            return String(cString: content)
        }
        var mem: UnsafeMutablePointer<xmlChar>? = nil
        var size: Int32 = 0
        htmlDocDumpMemory(docPtr, &mem, &size)
        guard let mem else { return "" }
        defer { xmlFree(mem) }
        return String(cString: mem)
    }

    /// Like DOMDocument::saveXML for a single node.
    public func saveXML(node: XMLNode? = nil) -> String {
        if let node {
            let buf = xmlBufferCreate()!
            defer { xmlBufferFree(buf) }
            xmlNodeDump(buf, docPtr, node.ptr, 0, 0)
            guard let content = xmlBufferContent(buf) else { return "" }
            return String(cString: content)
        }
        var mem: UnsafeMutablePointer<xmlChar>? = nil
        var size: Int32 = 0
        xmlDocDumpMemory(docPtr, &mem, &size)
        guard let mem else { return "" }
        defer { xmlFree(mem) }
        return String(cString: mem)
    }
}

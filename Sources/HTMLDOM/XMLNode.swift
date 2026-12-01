// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import CLibXML2
import Foundation

/// Node types, mirroring PHP's XML_*_NODE constants where relevant.
public enum NodeType {
    case element
    case attribute
    case text
    case cdata
    case comment
    case document
    case documentType
    case processingInstruction
    case other
}

/// Wrapper over libxml2 xmlNode, mirroring PHP's DOMNode.
///
/// Identity: two wrappers are `==` iff they wrap the same underlying node.
/// Use `==` where PHP code used `===`/`isSameNode()`.
public class XMLNode: Equatable, Hashable, CustomStringConvertible {
    /// Underlying pointer. `var` because libxml can merge adjacent text nodes
    /// on insertion, in which case the wrapper is repointed at the survivor.
    var ptr: xmlNodePtr
    public let document: HTMLDocument

    required init(ptr: xmlNodePtr, document: HTMLDocument) {
        self.ptr = ptr
        self.document = document
    }

    static func wrap(_ ptr: xmlNodePtr, document: HTMLDocument) -> XMLNode {
        if ptr.pointee.type == XML_ELEMENT_NODE {
            return XMLElement(ptr: ptr, document: document)
        }
        return XMLNode(ptr: ptr, document: document)
    }

    public static func == (lhs: XMLNode, rhs: XMLNode) -> Bool {
        lhs.ptr == rhs.ptr
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ptr)
    }

    public func isSameNode(_ other: XMLNode?) -> Bool {
        guard let other else { return false }
        return ptr == other.ptr
    }

    public var description: String {
        "<XMLNode \(nodeName)>"
    }

    // MARK: - Basic properties

    public var nodeType: NodeType {
        switch ptr.pointee.type {
        case XML_ELEMENT_NODE: return .element
        case XML_ATTRIBUTE_NODE: return .attribute
        case XML_TEXT_NODE: return .text
        case XML_CDATA_SECTION_NODE: return .cdata
        case XML_COMMENT_NODE: return .comment
        case XML_DOCUMENT_NODE, XML_HTML_DOCUMENT_NODE: return .document
        case XML_DTD_NODE, XML_DOCUMENT_TYPE_NODE: return .documentType
        case XML_PI_NODE: return .processingInstruction
        default: return .other
        }
    }

    /// PHP-style node name: tag name for elements, "#text", "#comment", etc.
    public var nodeName: String {
        switch nodeType {
        case .text: return "#text"
        case .cdata: return "#cdata-section"
        case .comment: return "#comment"
        case .document: return "#document"
        default:
            guard let name = ptr.pointee.name else { return "" }
            return String(cString: name)
        }
    }

    /// Text content of this node and all descendants (DOMNode::textContent).
    public var textContent: String {
        get {
            guard let content = xmlNodeGetContent(ptr) else { return "" }
            defer { xmlFree(content) }
            return String(cString: content)
        }
        set {
            removeAllChildren()
            let text = xmlNewDocText(document.docPtr, Array(newValue.utf8) + [0])!
            xmlAddChild(ptr, text)
        }
    }

    /// DOMNode::nodeValue — content for text/comment nodes, nil for elements.
    public var nodeValue: String? {
        get {
            switch nodeType {
            case .text, .cdata, .comment:
                guard let content = ptr.pointee.content else { return "" }
                return String(cString: content)
            default:
                return nil
            }
        }
        set {
            switch nodeType {
            case .text, .cdata, .comment:
                xmlNodeSetContent(ptr, Array((newValue ?? "").utf8) + [0])
            default:
                break
            }
        }
    }

    // MARK: - Tree navigation

    public var parentNode: XMLNode? {
        guard let parent = ptr.pointee.parent,
              parent.pointee.type != XML_DOCUMENT_NODE,
              parent.pointee.type != XML_HTML_DOCUMENT_NODE else { return nil }
        return XMLNode.wrap(parent, document: document)
    }

    /// True when the parent is the document itself (root element position).
    public var parentIsDocument: Bool {
        guard let parent = ptr.pointee.parent else { return false }
        return parent.pointee.type == XML_DOCUMENT_NODE || parent.pointee.type == XML_HTML_DOCUMENT_NODE
    }

    public var firstChild: XMLNode? {
        ptr.pointee.children.map { XMLNode.wrap($0, document: document) }
    }

    public var lastChild: XMLNode? {
        ptr.pointee.last.map { XMLNode.wrap($0, document: document) }
    }

    public var nextSibling: XMLNode? {
        ptr.pointee.next.map { XMLNode.wrap($0, document: document) }
    }

    public var previousSibling: XMLNode? {
        ptr.pointee.prev.map { XMLNode.wrap($0, document: document) }
    }

    /// Snapshot of child nodes (safe to mutate the tree while iterating).
    public var childNodes: [XMLNode] {
        var result: [XMLNode] = []
        var cur = ptr.pointee.children
        while let c = cur {
            result.append(XMLNode.wrap(c, document: document))
            cur = c.pointee.next
        }
        return result
    }

    public var hasChildNodes: Bool {
        ptr.pointee.children != nil
    }

    public var ownerDocument: HTMLDocument {
        document
    }

    // MARK: - Tree mutation

    /// Like DOMNode::appendChild. Moves the node (unlinking it first if needed).
    @discardableResult
    public func appendChild(_ child: XMLNode) -> XMLNode {
        let cp = child.ptr
        xmlUnlinkNode(cp)
        if let result = xmlAddChild(ptr, cp) {
            document.clearOrphan(cp)
            if result != cp {
                // libxml merged adjacent text nodes and freed `cp`.
                child.ptr = result
            }
        }
        return child
    }

    /// Like DOMNode::insertBefore. `ref` nil appends.
    @discardableResult
    public func insertBefore(_ newNode: XMLNode, _ ref: XMLNode?) -> XMLNode {
        guard let ref else { return appendChild(newNode) }
        let np = newNode.ptr
        xmlUnlinkNode(np)
        if let result = xmlAddPrevSibling(ref.ptr, np) {
            document.clearOrphan(np)
            if result != np {
                newNode.ptr = result
            }
        }
        return newNode
    }

    /// Like DOMNode::removeChild — unlinks and returns the child.
    @discardableResult
    public func removeChild(_ child: XMLNode) -> XMLNode {
        xmlUnlinkNode(child.ptr)
        document.markOrphan(child.ptr)
        return child
    }

    /// Unlink this node from its parent (convenience for
    /// `$node->parentNode->removeChild($node)`).
    public func remove() {
        xmlUnlinkNode(ptr)
        document.markOrphan(ptr)
    }

    /// Like DOMNode::replaceChild(new, old) — returns the old node.
    @discardableResult
    public func replaceChild(_ newNode: XMLNode, _ oldNode: XMLNode) -> XMLNode {
        let np = newNode.ptr
        xmlUnlinkNode(np)
        xmlReplaceNode(oldNode.ptr, np)
        document.clearOrphan(np)
        document.markOrphan(oldNode.ptr)
        return oldNode
    }

    /// Like DOMNode::cloneNode.
    public func cloneNode(deep: Bool = false) -> XMLNode? {
        guard let copy = xmlDocCopyNode(ptr, document.docPtr, deep ? 1 : 2) else { return nil }
        document.markOrphan(copy)
        return XMLNode.wrap(copy, document: document)
    }

    /// Like DOMNode::normalize — merge adjacent text node children, recursively.
    public func normalize() {
        var cur = ptr.pointee.children
        while let c = cur {
            let next = c.pointee.next
            if c.pointee.type == XML_TEXT_NODE, let n = next, n.pointee.type == XML_TEXT_NODE {
                if let content = xmlNodeGetContent(n) {
                    xmlNodeAddContent(c, content)
                    xmlFree(content)
                }
                xmlUnlinkNode(n)
                document.markOrphan(n)
                // stay on `c` to merge any further adjacent text nodes
                continue
            }
            if c.pointee.type == XML_ELEMENT_NODE {
                XMLNode.wrap(c, document: document).normalize()
            }
            cur = next
        }
    }

    func removeAllChildren() {
        var cur = ptr.pointee.children
        while let c = cur {
            let next = c.pointee.next
            xmlUnlinkNode(c)
            document.markOrphan(c)
            cur = next
        }
    }

    // MARK: - Serialization helpers

    /// Serialized HTML of this node including its own tag (outer HTML).
    public var outerHTML: String {
        document.saveHTML(node: self)
    }

    /// Search helper shared by document/element getElementsByTagName.
    static func collectElements(named name: String, from root: xmlNodePtr, includeSelf: Bool,
                                document: HTMLDocument, into result: inout [XMLElement]) {
        let wildcard = (name == "*")
        func matches(_ node: xmlNodePtr) -> Bool {
            guard node.pointee.type == XML_ELEMENT_NODE else { return false }
            if wildcard { return true }
            guard let n = node.pointee.name else { return false }
            return String(cString: n).lowercased() == name.lowercased()
        }
        func walk(_ node: xmlNodePtr) {
            if matches(node) {
                result.append(XMLNode.wrap(node, document: document) as! XMLElement)
            }
            var child = node.pointee.children
            while let c = child {
                walk(c)
                child = c.pointee.next
            }
        }
        if includeSelf {
            walk(root)
        } else {
            var child = root.pointee.children
            while let c = child {
                walk(c)
                child = c.pointee.next
            }
        }
    }
}

/// Wrapper mirroring PHP's DOMElement.
public final class XMLElement: XMLNode {
    /// Lowercased tag name (libxml's HTML parser lowercases on parse).
    public var tagName: String {
        guard let name = ptr.pointee.name else { return "" }
        return String(cString: name)
    }

    // MARK: - Attributes

    /// Like DOMElement::getAttribute — returns "" when absent (PHP behavior).
    public func getAttribute(_ name: String) -> String {
        guard let value = xmlGetProp(ptr, Array(name.utf8) + [0]) else { return "" }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    public func hasAttribute(_ name: String) -> Bool {
        xmlHasProp(ptr, Array(name.utf8) + [0]) != nil
    }

    public func setAttribute(_ name: String, _ value: String) {
        xmlSetProp(ptr, Array(name.utf8) + [0], Array(value.utf8) + [0])
    }

    public func removeAttribute(_ name: String) {
        xmlUnsetProp(ptr, Array(name.utf8) + [0])
    }

    /// Ordered attribute list (name/value pairs).
    public var attributes: [(name: String, value: String)] {
        var result: [(String, String)] = []
        var attr = ptr.pointee.properties
        while let a = attr {
            if let name = a.pointee.name {
                let n = String(cString: name)
                result.append((n, getAttribute(n)))
            }
            attr = a.pointee.next
        }
        return result
    }

    // MARK: - Search

    /// Descendant elements with the given tag name ("*" matches all).
    /// Snapshot list (unlike PHP's live DOMNodeList) — safe during mutation.
    public func getElementsByTagName(_ name: String) -> [XMLElement] {
        var result: [XMLElement] = []
        XMLNode.collectElements(named: name, from: ptr, includeSelf: false,
                                document: document, into: &result)
        return result
    }

    // MARK: - Inner HTML

    /// Serialized HTML of the element's children.
    public var innerHTML: String {
        get {
            var html = ""
            for child in childNodes {
                html += document.saveHTML(node: child)
            }
            return html
        }
        set {
            removeAllChildren()
            for node in document.createFragment(html: newValue) {
                appendChild(node)
            }
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import CLibXML2
import Foundation

/// Result of an XPath evaluation, mirroring what PHP's DOMXPath::evaluate can
/// return: a node list, or a typed scalar (from string(), count(), etc.).
public enum XPathValue {
    case nodeSet([XMLNode])
    case string(String)
    case number(Double)
    case boolean(Bool)
    case undefined

    public var nodes: [XMLNode] {
        if case .nodeSet(let n) = self { return n }
        return []
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }
}

/// Wrapper mirroring PHP's DOMXPath.
public final class XPath {
    private let ctx: xmlXPathContextPtr
    public let document: HTMLDocument

    public init(document: HTMLDocument) {
        self.document = document
        self.ctx = xmlXPathNewContext(document.docPtr)
    }

    deinit {
        xmlXPathFreeContext(ctx)
    }

    /// Like DOMXPath::query — returns matching nodes in document order,
    /// or an empty array for invalid expressions / non-node results.
    public func query(_ expression: String, _ contextNode: XMLNode? = nil) -> [XMLNode] {
        evaluate(expression, contextNode).nodes
    }

    /// Like DOMXPath::evaluate — handles node-set and scalar results.
    public func evaluate(_ expression: String, _ contextNode: XMLNode? = nil) -> XPathValue {
        if let contextNode {
            ctx.pointee.node = contextNode.ptr
        } else {
            ctx.pointee.node = UnsafeMutableRawPointer(document.docPtr)
                .assumingMemoryBound(to: xmlNode.self)
        }
        guard let result = xmlXPathEvalExpression(Array(expression.utf8) + [0], ctx) else {
            return .undefined
        }
        defer { xmlXPathFreeObject(result) }

        switch result.pointee.type {
        case XPATH_NODESET:
            guard let nodeSet = result.pointee.nodesetval else { return .nodeSet([]) }
            var nodes: [XMLNode] = []
            for i in 0..<Int(nodeSet.pointee.nodeNr) {
                if let node = nodeSet.pointee.nodeTab[i] {
                    // Skip attribute/namespace results; ports only use element/text sets.
                    if node.pointee.type == XML_ATTRIBUTE_NODE {
                        nodes.append(XMLNode(ptr: node, document: document))
                    } else {
                        nodes.append(XMLNode.wrap(node, document: document))
                    }
                }
            }
            return .nodeSet(nodes)
        case XPATH_STRING:
            guard let s = result.pointee.stringval else { return .string("") }
            return .string(String(cString: s))
        case XPATH_NUMBER:
            return .number(result.pointee.floatval)
        case XPATH_BOOLEAN:
            return .boolean(result.pointee.boolval != 0)
        default:
            return .undefined
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  HTMLParsing.swift
//  BrowserKit — JSDOM tier
//
//  Bridges HTML text and the live DOMNode tree in both directions: SwiftSoup does
//  the tolerant parsing (reused, not re-implemented); serialization back to HTML
//  is our own so the mutated tree can re-enter the extractor chain.
//

import Foundation
import SwiftSoup

enum HTMLParsing {
    /// Void elements have no closing tag or children.
    static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]
    /// Raw-text elements whose text children are serialized verbatim (not escaped).
    static let rawTextElements: Set<String> = ["script", "style"]

    // MARK: Parse

    /// Parses a full HTML document into a `#document` root.
    static func parseDocument(_ html: String) -> DOMNode {
        let root = DOMNode(kind: .document, name: "#document")
        guard let document = try? SwiftSoup.parse(html) else { return root }
        for child in document.getChildNodes() {
            if let node = convert(child) { root.appendChild(node) }
        }
        // Ensure there is always an <html> with <head>/<body> for host lookups.
        if root.documentElement == nil {
            root.appendChild(DOMNode(kind: .element, name: "html"))
        }
        return root
    }

    /// Parses an HTML fragment (for `innerHTML =`) into a list of nodes.
    static func parseFragment(_ html: String) -> [DOMNode] {
        guard let body = try? SwiftSoup.parseBodyFragment(html).body() else { return [] }
        return body.getChildNodes().compactMap { convert($0) }
    }

    private static func convert(_ node: SwiftSoup.Node) -> DOMNode? {
        if let element = node as? SwiftSoup.Element {
            let converted = DOMNode(kind: .element, name: element.tagName().lowercased())
            if let attributes = element.getAttributes() {
                for attribute in attributes.asList() {
                    converted.attributes.append((attribute.getKey().lowercased(), attribute.getValue()))
                }
            }
            for child in element.getChildNodes() {
                if let childNode = convert(child) { converted.appendChild(childNode) }
            }
            return converted
        }
        if let text = node as? SwiftSoup.TextNode {
            let converted = DOMNode(kind: .text, name: "#text")
            converted.data = text.getWholeText()
            return converted
        }
        if let dataNode = node as? SwiftSoup.DataNode {
            // <script>/<style> body arrives as a DataNode; keep it as raw text.
            let converted = DOMNode(kind: .text, name: "#text")
            converted.data = dataNode.getWholeData()
            return converted
        }
        if let comment = node as? SwiftSoup.Comment {
            let converted = DOMNode(kind: .comment, name: "#comment")
            converted.data = comment.getData()
            return converted
        }
        return nil
    }

    // MARK: Serialize

    /// Serializes a node (and descendants) back to HTML.
    static func serialize(_ node: DOMNode) -> String {
        switch node.kind {
        case .document:
            return node.children.map { serialize($0) }.joined()
        case .text:
            return escapeText(node.data)
        case .comment:
            return "<!--\(node.data)-->"
        case .element:
            let tag = node.name
            var html = "<\(tag)"
            for (name, value) in node.attributes { html += " \(name)=\"\(escapeAttribute(value))\"" }
            html += ">"
            if voidElements.contains(tag) { return html }
            let raw = rawTextElements.contains(tag)
            // Shadow content first, so a web component's rendered output is visible
            // to the extractor (we deliberately don't model shadow encapsulation).
            if let shadow = node.shadowRoot {
                for child in shadow.children { html += serialize(child) }
            }
            for child in node.children {
                if raw, child.kind == .text { html += child.data } else { html += serialize(child) }
            }
            html += "</\(tag)>"
            return html
        }
    }

    /// The inner HTML of an element (its children serialized).
    static func innerHTML(_ node: DOMNode) -> String {
        let raw = rawTextElements.contains(node.name)
        return node.children.map { child in
            (raw && child.kind == .text) ? child.data : serialize(child)
        }.joined()
    }

    private static func escapeText(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttribute(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

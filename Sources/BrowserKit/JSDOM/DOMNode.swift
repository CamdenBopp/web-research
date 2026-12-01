// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  DOMNode.swift
//  BrowserKit — JSDOM tier
//
//  The document tree the interpreter mutates. Parsed from HTML with SwiftSoup,
//  then owned as our own reference-typed nodes so JS can restructure it and we
//  can serialize the result back to HTML for the extractor chain. A small CSS
//  selector matcher backs querySelector.
//

import Foundation
import SwiftSoup

/// A node in the live document tree. Elements carry ordered attributes and
/// children; text/comment nodes carry `data`. A lazily-created `wrapper` gives
/// each node a stable JS object so identity (`el === el`, `parentNode`) holds.
final class DOMNode {
    enum Kind { case document, element, text, comment }

    let kind: Kind
    /// Lowercased tag for elements; "#text" / "#comment" / "#document" otherwise.
    var name: String
    var attributes: [(name: String, value: String)] = []
    var children: [DOMNode] = []
    weak var parent: DOMNode?
    var data: String = ""
    /// Lazy JS wrapper, installed by the DOM host layer for identity/mutation.
    var wrapper: JSObject?
    /// A shadow root attached via `element.attachShadow`. Its content is included
    /// in serialization so extraction sees web-component output (no encapsulation).
    var shadowRoot: DOMNode?

    init(kind: Kind, name: String) {
        self.kind = kind
        self.name = name
    }

    // MARK: Attributes

    func attribute(_ name: String) -> String? {
        let lower = name.lowercased()
        return attributes.first { $0.name == lower }?.value
    }

    func setAttribute(_ name: String, _ value: String) {
        let lower = name.lowercased()
        if let index = attributes.firstIndex(where: { $0.name == lower }) { attributes[index].value = value }
        else { attributes.append((lower, value)) }
    }

    func removeAttribute(_ name: String) {
        let lower = name.lowercased()
        attributes.removeAll { $0.name == lower }
    }

    var elementChildren: [DOMNode] { children.filter { $0.kind == .element } }

    // MARK: Tree mutation

    @discardableResult
    /// Inserting a node that is self or one of self's ancestors would make the tree
    /// cyclic, and serialization/traversal would then loop forever. Real DOM throws
    /// HierarchyRequestError; we just refuse the insertion (no crash, no hang).
    private func wouldCycle(inserting node: DOMNode) -> Bool {
        var current: DOMNode? = self
        while let candidate = current {
            if candidate === node { return true }
            current = candidate.parent
        }
        return false
    }

    @discardableResult
    func appendChild(_ node: DOMNode) -> DOMNode {
        guard !wouldCycle(inserting: node) else { return node }
        node.removeFromParent()
        node.parent = self
        children.append(node)
        return node
    }

    @discardableResult
    func insertBefore(_ node: DOMNode, reference: DOMNode?) -> DOMNode {
        guard !wouldCycle(inserting: node) else { return node }
        node.removeFromParent()
        node.parent = self
        if let reference, let index = children.firstIndex(where: { $0 === reference }) {
            children.insert(node, at: index)
        } else {
            children.append(node)
        }
        return node
    }

    @discardableResult
    func removeChild(_ node: DOMNode) -> DOMNode {
        children.removeAll { $0 === node }
        node.parent = nil
        return node
    }

    func removeFromParent() {
        parent?.children.removeAll { $0 === self }
        parent = nil
    }

    func replaceChildrenWith(_ nodes: [DOMNode]) {
        for child in children { child.parent = nil }
        children = nodes
        for node in nodes { node.parent = self }
    }

    // MARK: Text

    /// `textContent`: concatenated descendant text.
    var textContent: String {
        switch kind {
        case .text, .comment: return data
        default: return children.map { $0.textContent }.joined()
        }
    }

    func setTextContent(_ text: String) {
        let node = DOMNode(kind: .text, name: "#text")
        node.data = text
        replaceChildrenWith(text.isEmpty ? [] : [node])
    }

    // MARK: Traversal

    /// Depth-first element visit (self included when an element).
    func forEachElement(_ visit: (DOMNode) -> Void) {
        if kind == .element { visit(self) }
        for child in children { child.forEachElement(visit) }
    }

    /// The document element (`<html>`), searching from a document node.
    var documentElement: DOMNode? {
        elementChildren.first { $0.name == "html" } ?? elementChildren.first
    }

    func firstElement(named tag: String) -> DOMNode? {
        var found: DOMNode?
        forEachElement { if found == nil, $0.name == tag { found = $0 } }
        return found
    }
}

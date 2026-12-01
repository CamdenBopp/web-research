// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Selectors.swift
//  BrowserKit — JSDOM tier
//
//  A compact CSS selector matcher for querySelector/querySelectorAll: tag, #id,
//  .class, *, comma groups, the descendant / child combinators, and attribute
//  clauses [attr], [attr=v], [attr^=v], [attr$=v], [attr*=v], [attr~=v], [attr|=v].
//  Enough for the selectors bootstrap scripts actually use; pseudo classes and
//  sibling combinators are out of scope (they simply don't match).
//

import Foundation

enum CSSSelector {
    /// How an `[attr…]` clause compares. `exists` is `[attr]` (value ignored);
    /// the rest mirror the CSS attribute operators.
    private enum AttrOp {
        case exists      // [attr]
        case exact       // [attr=v]
        case prefix      // [attr^=v]
        case suffix      // [attr$=v]
        case substring   // [attr*=v]
        case word        // [attr~=v]  (space-separated word list contains v)
        case dash        // [attr|=v]  (v, or v followed by "-")
    }

    private struct Compound {
        var tag: String?          // nil or "*" means any
        var id: String?
        var classes: [String] = []
        var attributes: [(name: String, op: AttrOp, value: String?)] = []
        var isScope = false       // `:scope` — matches only the query's root element
        var pseudos: [String] = [] // structural pseudo-classes (nth-child, first-child, …)
    }

    private enum Combinator { case descendant, child }

    private struct Group {
        var compounds: [Compound]
        var combinators: [Combinator] // count == compounds.count - 1
    }

    /// All elements under `root` matching `selector`, in document order.
    static func query(_ root: DOMNode, _ selector: String, firstOnly: Bool) -> [DOMNode] {
        let groups = selector.split(separator: ",").compactMap { parseGroup(String($0)) }
        guard !groups.isEmpty else { return [] }
        var results: [DOMNode] = []
        root.forEachElement { element in
            for group in groups where matches(element, group, scope: root) {
                results.append(element)
                break
            }
        }
        return firstOnly ? Array(results.prefix(1)) : results
    }

    // MARK: Matching (right-to-left)

    private static func matches(_ element: DOMNode, _ group: Group, scope: DOMNode) -> Bool {
        guard let last = group.compounds.last, matches(element, last, scope: scope) else { return false }
        var current = element
        var index = group.compounds.count - 2
        while index >= 0 {
            let combinator = group.combinators[index]
            let target = group.compounds[index]
            switch combinator {
            case .child:
                guard let parent = current.parent, parent.kind == .element, matches(parent, target, scope: scope) else { return false }
                current = parent
            case .descendant:
                var ancestor = current.parent
                var matched = false
                while let node = ancestor, node.kind == .element {
                    if matches(node, target, scope: scope) { current = node; matched = true; break }
                    ancestor = node.parent
                }
                if !matched { return false }
            }
            index -= 1
        }
        return true
    }

    private static func matches(_ element: DOMNode, _ compound: Compound, scope: DOMNode) -> Bool {
        if compound.isScope, element !== scope { return false } // `:scope` is the query root
        if let tag = compound.tag, tag != "*", tag != element.name { return false }
        if let id = compound.id, element.attribute("id") != id { return false }
        if !compound.classes.isEmpty {
            let classList = Set((element.attribute("class") ?? "").split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init))
            for className in compound.classes where !classList.contains(className) { return false }
        }
        for attribute in compound.attributes {
            guard let value = element.attribute(attribute.name) else { return false }
            let expected = attribute.value ?? ""
            switch attribute.op {
            case .exists:
                break
            case .exact:
                if value != expected { return false }
            case .prefix:
                if expected.isEmpty || !value.hasPrefix(expected) { return false }
            case .suffix:
                if expected.isEmpty || !value.hasSuffix(expected) { return false }
            case .substring:
                if expected.isEmpty || !value.contains(expected) { return false }
            case .word:
                if expected.isEmpty { return false }
                let words = value.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
                if !words.contains(expected) { return false }
            case .dash:
                if !(value == expected || value.hasPrefix(expected + "-")) { return false }
            }
        }
        for pseudo in compound.pseudos where !matchesPseudo(element, pseudo) { return false }
        return true
    }

    /// Structural pseudo-classes based on the element's position among its element
    /// siblings. Unrecognized pseudos (`:hover`, `:focus`, …) match (are ignored).
    private static func matchesPseudo(_ element: DOMNode, _ pseudo: String) -> Bool {
        func siblings() -> [DOMNode] { (element.parent?.children ?? []).filter { $0.kind == .element } }
        switch pseudo {
        case "first-child": return siblings().first === element
        case "last-child": return siblings().last === element
        case "only-child": let s = siblings(); return s.count == 1 && s.first === element
        default:
            guard pseudo.hasPrefix("nth-child(") , pseudo.hasSuffix(")") else { return true } // unknown pseudo: ignore
            let arg = String(pseudo.dropFirst("nth-child(".count).dropLast()).trimmingCharacters(in: .whitespaces)
            let s = siblings()
            guard let position = s.firstIndex(where: { $0 === element }).map({ $0 + 1 }) else { return false } // 1-based
            switch arg {
            case "odd": return position % 2 == 1
            case "even": return position % 2 == 0
            default: return Int(arg) == position // the common `nth-child(k)` literal form
            }
        }
    }

    // MARK: Parsing

    private static func parseGroup(_ text: String) -> Group? {
        var compounds: [Compound] = []
        var combinators: [Combinator] = []
        var tokens: [String] = []
        // Split on whitespace, keeping `>` as its own token.
        var current = ""
        for character in text {
            if character == " " || character == "\t" || character == "\n" {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else if character == ">" {
                if !current.isEmpty { tokens.append(current); current = "" }
                tokens.append(">")
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }

        var pendingCombinator: Combinator = .descendant
        var expectCompound = true
        for token in tokens {
            if token == ">" { pendingCombinator = .child; expectCompound = true; continue }
            guard let compound = parseCompound(token) else { continue }
            if !compounds.isEmpty { combinators.append(pendingCombinator) }
            compounds.append(compound)
            pendingCombinator = .descendant
            expectCompound = false
        }
        _ = expectCompound
        return compounds.isEmpty ? nil : Group(compounds: compounds, combinators: combinators)
    }

    private static func parseCompound(_ text: String) -> Compound? {
        var compound = Compound()
        let characters = Array(text)
        var index = 0

        func readName() -> String {
            var name = ""
            while index < characters.count, !"#.[:".contains(characters[index]) {
                name.append(characters[index]); index += 1
            }
            return name
        }

        // Leading tag (or *).
        if index < characters.count, !"#.[:".contains(characters[index]) {
            let tag = readName()
            compound.tag = tag.lowercased()
        }
        while index < characters.count {
            let marker = characters[index]; index += 1
            switch marker {
            case "#":
                var id = ""
                while index < characters.count, !"#.[:".contains(characters[index]) { id.append(characters[index]); index += 1 }
                compound.id = id
            case ".":
                var className = ""
                while index < characters.count, !"#.[:".contains(characters[index]) { className.append(characters[index]); index += 1 }
                if !className.isEmpty { compound.classes.append(className) }
            case ":":
                // A pseudo-class. `:scope` targets the query root; the structural ones
                // (`:first-child`, `:last-child`, `:only-child`, `:nth-child(…)`) are
                // stored and matched; anything else (`:hover`, …) is still ignored.
                // The `(…)` of a functional pseudo isn't a compound delimiter, so read
                // through it.
                var pseudo = ""
                while index < characters.count, !"#.[:".contains(characters[index]) { pseudo.append(characters[index]); index += 1 }
                let name = pseudo.lowercased()
                if name == "scope" { compound.isScope = true } else { compound.pseudos.append(name) }
            case "[":
                var body = ""
                while index < characters.count, characters[index] != "]" { body.append(characters[index]); index += 1 }
                if index < characters.count { index += 1 } // consume ]
                if let equals = body.firstIndex(of: "=") {
                    var nameEnd = equals
                    var op: AttrOp = .exact
                    if equals > body.startIndex {
                        let prev = body[body.index(before: equals)]
                        switch prev {
                        case "^": op = .prefix
                        case "$": op = .suffix
                        case "*": op = .substring
                        case "~": op = .word
                        case "|": op = .dash
                        default: op = .exact
                        }
                        if op != .exact { nameEnd = body.index(before: equals) }
                    }
                    let name = String(body[..<nameEnd]).trimmingCharacters(in: .whitespaces)
                    var value = String(body[body.index(after: equals)...]).trimmingCharacters(in: .whitespaces)
                    value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    compound.attributes.append((name.lowercased(), op, value))
                } else {
                    compound.attributes.append((body.trimmingCharacters(in: .whitespaces).lowercased(), .exists, nil))
                }
            default:
                break
            }
        }
        return compound
    }
}

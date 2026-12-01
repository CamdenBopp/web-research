// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  DOM.swift
//  BrowserKit — JSDOM tier
//
//  The `document` / element host surface the interpreter exposes to scripts. Each
//  DOMNode gets one lazily-built JS wrapper (so identity holds), carrying the
//  common Node/Element API: innerHTML/textContent get+set, children/parent/
//  siblings, appendChild/insertBefore/remove, get/setAttribute, classList,
//  querySelector(All), and the document factory methods.
//

import Foundation

/// Per-render DOM/window state.
final class DOMEnvironment {
    let document: DOMNode
    var baseURL: URL
    var localStorage: [String: String] = [:]
    var sessionStorage: [String: String] = [:]
    /// Lifecycle listeners fired by the event loop after scripts run.
    var domContentLoadedListeners: [JSFunction] = []
    var loadListeners: [JSFunction] = []
    /// Per-node event listeners, keyed by node identity then event type.
    var eventListeners: [ObjectIdentifier: [String: [JSFunction]]] = [:]
    /// Listeners registered with `{ once: true }` — removed after they fire once.
    var onceListeners: Set<ObjectIdentifier> = []
    /// Custom-element definitions: tag name → constructor. Upgraded after scripts run.
    var customElements: [String: JSFunction] = [:]
    /// ES-module exports cached by absolute URL, plus a fetch counter and a depth
    /// guard so a graph of imports stays bounded.
    var moduleCache: [String: [String: JSValue]] = [:]
    var moduleFetches = 0
    var moduleDepth = 0
    /// Client-side navigations requested via location (recorded, not followed).
    var navigations: [String] = []
    /// Active MutationObservers, polled during the event-loop drain.
    var mutationObservers: [MutationObserverState] = []

    init(document: DOMNode, baseURL: URL) {
        self.document = document
        self.baseURL = baseURL
    }
}

/// One `observe()`d target. The observer polls a cheap subtree signature during
/// drain and fires its callback when it changes, bounded by `firesLeft` so a
/// callback that itself mutates the target can't loop forever.
final class MutationObserverState {
    let observerID: ObjectIdentifier
    let callback: JSFunction
    let target: DOMNode
    var lastSignature: Int
    var firesLeft: Int
    init(observerID: ObjectIdentifier, callback: JSFunction, target: DOMNode, signature: Int, firesLeft: Int) {
        self.observerID = observerID
        self.callback = callback
        self.target = target
        self.lastSignature = signature
        self.firesLeft = firesLeft
    }
}

extension JSInterpreter {
    // MARK: Node ⇄ value

    /// The JS wrapper for a node (stable per node), or `null`.
    func nodeValue(_ node: DOMNode?) -> JSValue {
        guard let node else { return .null }
        if let wrapper = node.wrapper { return .object(wrapper) }
        let wrapper = JSObject(className: node.kind == .document ? "HTMLDocument" : "HTMLElement")
        wrapper.host = node
        node.wrapper = wrapper
        installNodeSurface(wrapper, node)
        if node.kind == .document { installDocumentSurface(wrapper, node) }
        return .object(wrapper)
    }

    func nodeArray(_ nodes: [DOMNode]) -> JSValue {
        .array(JSArray(nodes.map { nodeValue($0) }))
    }

    /// Recovers the DOM node a wrapper stands for.
    func nodeFromValue(_ value: JSValue) -> DOMNode? {
        if case let .object(object) = value { return object.host as? DOMNode }
        return nil
    }

    /// Common attributes reflected as element properties (`el.href`, `img.src`, …).
    private static let reflectedAttributes: Set<String> = [
        "href", "src", "alt", "title", "value", "type", "name", "placeholder",
        "action", "method", "rel", "target", "content", "role", "lang", "srcset",
    ]

    // MARK: Node / element surface

    func installNodeSurface(_ wrapper: JSObject, _ node: DOMNode) {
        wrapper.nativeGet["nodeType"] = {
            .number(Double(node.kind == .element ? 1 : node.kind == .text ? 3 : node.kind == .comment ? 8 : 9))
        }
        wrapper.nativeGet["nodeName"] = { .string(node.kind == .element ? node.name.uppercased() : node.name) }
        wrapper.nativeGet["tagName"] = { .string(node.name.uppercased()) }
        wrapper.nativeGet["id"] = { .string(node.attribute("id") ?? "") }
        wrapper.nativeSet["id"] = { node.setAttribute("id", $0.toJSString) }
        wrapper.nativeGet["className"] = { .string(node.attribute("class") ?? "") }
        wrapper.nativeSet["className"] = { node.setAttribute("class", $0.toJSString) }
        wrapper.nativeGet["hidden"] = { .boolean(node.attribute("hidden") != nil) }
        wrapper.nativeSet["hidden"] = { if $0.toBoolean { node.setAttribute("hidden", "") } else { node.removeAttribute("hidden") } }

        wrapper.nativeGet["innerHTML"] = { .string(HTMLParsing.innerHTML(node)) }
        wrapper.nativeSet["innerHTML"] = { node.replaceChildrenWith(HTMLParsing.parseFragment($0.toJSString)) }
        wrapper.nativeGet["outerHTML"] = { .string(HTMLParsing.serialize(node)) }
        wrapper.nativeGet["textContent"] = { .string(node.textContent) }
        wrapper.nativeSet["textContent"] = { node.setTextContent($0.toJSString) }
        wrapper.nativeGet["innerText"] = { .string(node.textContent) }
        wrapper.nativeSet["innerText"] = { node.setTextContent($0.toJSString) }

        wrapper.nativeGet["children"] = { [self] in nodeArray(node.elementChildren) }
        wrapper.nativeGet["childNodes"] = { [self] in nodeArray(node.children) }
        wrapper.nativeGet["firstChild"] = { [self] in nodeValue(node.children.first) }
        wrapper.nativeGet["lastChild"] = { [self] in nodeValue(node.children.last) }
        wrapper.nativeGet["firstElementChild"] = { [self] in nodeValue(node.elementChildren.first) }
        wrapper.nativeGet["lastElementChild"] = { [self] in nodeValue(node.elementChildren.last) }
        wrapper.nativeGet["parentNode"] = { [self] in nodeValue(node.parent) }
        wrapper.nativeGet["parentElement"] = { [self] in nodeValue(node.parent?.kind == .element ? node.parent : nil) }
        wrapper.nativeGet["nextSibling"] = { [self] in nodeValue(sibling(node, offset: 1, elementsOnly: false)) }
        wrapper.nativeGet["previousSibling"] = { [self] in nodeValue(sibling(node, offset: -1, elementsOnly: false)) }
        wrapper.nativeGet["nextElementSibling"] = { [self] in nodeValue(sibling(node, offset: 1, elementsOnly: true)) }
        wrapper.nativeGet["previousElementSibling"] = { [self] in nodeValue(sibling(node, offset: -1, elementsOnly: true)) }
        wrapper.nativeGet["childElementCount"] = { .number(Double(node.elementChildren.count)) }
        // form.elements — the form's control descendants (an empty list on non-forms).
        wrapper.nativeGet["elements"] = { [self] in
            let controls: Set<String> = ["input", "select", "textarea", "button", "fieldset", "output"]
            var found: [DOMNode] = []
            node.forEachElement { if controls.contains($0.name), $0 !== node { found.append($0) } }
            return nodeArray(found)
        }

        wrapper.nativeGet["style"] = { [self] in styleObject(for: node) }
        wrapper.nativeGet["dataset"] = { [self] in datasetObject(for: node) }
        wrapper.nativeGet["classList"] = { [self] in classListObject(for: node) }
        wrapper.nativeGet["attributes"] = {
            .array(JSArray(node.attributes.map { attribute in
                let object = JSObject(className: "Attr")
                object.properties["name"] = .string(attribute.name)
                object.properties["value"] = .string(attribute.value)
                return .object(object)
            }))
        }

        for name in Self.reflectedAttributes {
            wrapper.nativeGet[name] = { .string(node.attribute(name) ?? "") }
            wrapper.nativeSet[name] = { node.setAttribute(name, $0.toJSString) }
        }

        // Element-specific collections/values — tables and form controls are content,
        // so scripts read these to process or render them. Set after the reflected
        // loop so `value` on a <textarea>/<select> wins over the attribute reflection.
        installElementSpecificSurface(wrapper, node)

        // Methods
        wrapper.properties["getAttribute"] = native("getAttribute") { args, _ in
            node.attribute(args.first?.toJSString ?? "").map { .string($0) } ?? .null
        }
        wrapper.properties["setAttribute"] = native("setAttribute") { args, _ in
            if args.count >= 2 { node.setAttribute(args[0].toJSString, args[1].toJSString) }
            return .undefined
        }
        wrapper.properties["removeAttribute"] = native("removeAttribute") { args, _ in
            node.removeAttribute(args.first?.toJSString ?? ""); return .undefined
        }
        wrapper.properties["hasAttribute"] = native("hasAttribute") { args, _ in
            .boolean(node.attribute(args.first?.toJSString ?? "") != nil)
        }
        wrapper.properties["appendChild"] = native("appendChild") { [self] args, _ in
            guard let child = nodeFromValue(args.first ?? .undefined) else { return .undefined }
            appendInto(node, child)
            return args.first ?? .undefined
        }
        wrapper.properties["append"] = native("append") { [self] args, _ in
            for arg in args { appendInto(node, coerceToNode(arg)) }
            return .undefined
        }
        wrapper.properties["prepend"] = native("prepend") { [self] args, _ in
            for arg in args.reversed() { insertInto(node, coerceToNode(arg), before: node.children.first) }
            return .undefined
        }
        wrapper.properties["replaceChildren"] = native("replaceChildren") { [self] args, _ in
            node.replaceChildrenWith([])           // clear, then batch-insert the new set
            for arg in args { appendInto(node, coerceToNode(arg)) }
            return .undefined
        }
        wrapper.properties["insertBefore"] = native("insertBefore") { [self] args, _ in
            guard let child = nodeFromValue(args.first ?? .undefined) else { return .undefined }
            let reference = args.count > 1 ? nodeFromValue(args[1]) : nil
            insertInto(node, child, before: reference)
            return args.first ?? .undefined
        }
        wrapper.properties["removeChild"] = native("removeChild") { [self] args, _ in
            if let child = nodeFromValue(args.first ?? .undefined) { node.removeChild(child) }
            return args.first ?? .undefined
        }
        wrapper.properties["replaceChild"] = native("replaceChild") { [self] args, _ in
            guard args.count >= 2, let new = nodeFromValue(args[0]), let old = nodeFromValue(args[1]) else { return .undefined }
            insertInto(node, new, before: old); node.removeChild(old)
            return args[1]
        }
        wrapper.properties["remove"] = native("remove") { _, _ in node.removeFromParent(); return .undefined }
        wrapper.properties["hasChildNodes"] = native("hasChildNodes") { _, _ in .boolean(!node.children.isEmpty) }
        wrapper.properties["cloneNode"] = native("cloneNode") { [self] args, _ in
            nodeValue(clone(node, deep: args.first?.toBoolean ?? false))
        }
        wrapper.properties["contains"] = native("contains") { [self] args, _ in
            guard let other = nodeFromValue(args.first ?? .undefined) else { return .boolean(false) }
            return .boolean(isDescendant(other, of: node))
        }
        wrapper.properties["querySelector"] = native("querySelector") { [self] args, _ in
            nodeValue(CSSSelector.query(node, args.first?.toJSString ?? "", firstOnly: true).first)
        }
        wrapper.properties["querySelectorAll"] = native("querySelectorAll") { [self] args, _ in
            nodeArray(CSSSelector.query(node, args.first?.toJSString ?? "", firstOnly: false))
        }
        wrapper.properties["getElementsByTagName"] = native("getElementsByTagName") { [self] args, _ in
            let tag = (args.first?.toJSString ?? "").lowercased()
            var matches: [DOMNode] = []
            node.forEachElement { if tag == "*" || $0.name == tag, $0 !== node { matches.append($0) } }
            return nodeArray(matches)
        }
        wrapper.properties["getElementsByClassName"] = native("getElementsByClassName") { [self] args, _ in
            nodeArray(CSSSelector.query(node, "." + (args.first?.toJSString ?? "").split(separator: " ").joined(separator: "."), firstOnly: false))
        }
        wrapper.properties["matches"] = native("matches") { args, _ in
            .boolean(!CSSSelector.query(node, args.first?.toJSString ?? "", firstOnly: false).filter { $0 === node }.isEmpty)
        }
        wrapper.properties["closest"] = native("closest") { [self] args, _ in
            let selector = args.first?.toJSString ?? ""
            var current: DOMNode? = node
            while let candidate = current {
                if candidate.kind == .element, !CSSSelector.query(candidate, selector, firstOnly: false).filter({ $0 === candidate }).isEmpty {
                    return nodeValue(candidate)
                }
                current = candidate.parent
            }
            return .null
        }
        wrapper.properties["insertAdjacentHTML"] = native("insertAdjacentHTML") { [self] args, _ in
            guard args.count >= 2 else { return .undefined }
            let nodes = HTMLParsing.parseFragment(args[1].toJSString)
            switch args[0].toJSString {
            case "beforeend": for child in nodes { appendInto(node, child) }
            case "afterbegin": for child in nodes.reversed() { node.insertBefore(child, reference: node.children.first) }
            case "beforebegin": if let parent = node.parent { for child in nodes { parent.insertBefore(child, reference: node) } }
            case "afterend": if let parent = node.parent { for child in nodes.reversed() { parent.insertBefore(child, reference: sibling(node, offset: 1, elementsOnly: false)) } }
            default: break
            }
            return .undefined
        }
        wrapper.properties["insertAdjacentElement"] = native("insertAdjacentElement") { [self] args, _ in
            guard args.count >= 2, let inserted = nodeFromValue(args[1]) else { return .null }
            place(inserted, adjacentTo: node, position: args[0].toJSString)
            return args[1]
        }
        wrapper.properties["insertAdjacentText"] = native("insertAdjacentText") { [self] args, _ in
            guard args.count >= 2 else { return .undefined }
            let text = DOMNode(kind: .text, name: "#text"); text.data = args[1].toJSString
            place(text, adjacentTo: node, position: args[0].toJSString)
            return .undefined
        }
        // `el.before(x)` / `.after(x)` / `.replaceWith(x)` — accept nodes or strings.
        wrapper.properties["before"] = native("before") { [self] args, _ in
            guard let parent = node.parent else { return .undefined }
            for arg in args { insertInto(parent, coerceToNode(arg), before: node) }
            return .undefined
        }
        wrapper.properties["after"] = native("after") { [self] args, _ in
            guard let parent = node.parent else { return .undefined }
            let reference = sibling(node, offset: 1, elementsOnly: false)
            for arg in args { insertInto(parent, coerceToNode(arg), before: reference) }
            return .undefined
        }
        wrapper.properties["replaceWith"] = native("replaceWith") { [self] args, _ in
            guard let parent = node.parent else { return .undefined }
            for arg in args { insertInto(parent, coerceToNode(arg), before: node) }
            parent.removeChild(node)
            return .undefined
        }
        wrapper.properties["toggleAttribute"] = native("toggleAttribute") { args, _ in
            let name = args.first?.toJSString ?? ""
            let shouldHave = args.count > 1 ? args[1].toBoolean : (node.attribute(name) == nil)
            if shouldHave { node.setAttribute(name, node.attribute(name) ?? "") } else { node.removeAttribute(name) }
            return .boolean(shouldHave)
        }
        wrapper.properties["getAttributeNames"] = native("getAttributeNames") { _, _ in
            .array(JSArray(node.attributes.map { JSValue.string($0.name) }))
        }
        // `<template>.content` is a fragment holding (a deep clone of) its children,
        // so `template.content.cloneNode(true)` and queries into it work.
        wrapper.nativeGet["content"] = { [self] in
            guard node.name == "template" else { return .undefined }
            let fragment = DOMNode(kind: .element, name: "#fragment")
            for child in node.children { fragment.appendChild(clone(child, deep: true)) }
            return nodeValue(fragment)
        }
        // Event handling: real per-node listeners; document lifecycle types also
        // feed the event loop's DOMContentLoaded/load queues.
        wrapper.properties["addEventListener"] = native("addEventListener") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.count > 1 ? args[1] : nil else { return .undefined }
            // Third arg is a boolean (capture) or an options object; honor { once }.
            var once = false
            if args.count > 2, case let .object(options) = args[2], (try? options.get("once"))?.toBoolean == true { once = true }
            self.addListener(fn, type: args.first?.toJSString ?? "", on: node, once: once)
            return .undefined
        }
        wrapper.properties["removeEventListener"] = native("removeEventListener") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.count > 1 ? args[1] : nil else { return .undefined }
            self.removeListener(fn, type: args.first?.toJSString ?? "", on: node)
            return .undefined
        }
        wrapper.properties["dispatchEvent"] = native("dispatchEvent") { [weak self] args, _ in
            guard let self else { return .boolean(true) }
            return .boolean(await self.dispatchEvent(args.first ?? .undefined, on: node))
        }
        wrapper.properties["focus"] = native("focus") { _, _ in .undefined }
        wrapper.properties["blur"] = native("blur") { _, _ in .undefined }
        wrapper.properties["click"] = native("click") { [weak self] _, _ in
            guard let self else { return .undefined }
            _ = await self.dispatchEvent(self.makeEvent(type: "click", bubbles: true), on: node)
            return .undefined
        }
        wrapper.properties["attachShadow"] = native("attachShadow") { [self] _, _ in
            // A shadow root is a detached container whose content is included in
            // extraction (we don't model true encapsulation). One per host.
            if let existing = node.shadowRoot { return nodeValue(existing) }
            let root = DOMNode(kind: .element, name: "#shadow-root")
            node.shadowRoot = root
            return nodeValue(root)
        }
        wrapper.nativeGet["shadowRoot"] = { [self] in nodeValue(node.shadowRoot) }
        wrapper.properties["scrollIntoView"] = native("scrollIntoView") { _, _ in .undefined }
        wrapper.properties["getBoundingClientRect"] = native("getBoundingClientRect") { _, _ in
            let rect = JSObject(className: "DOMRect")
            for key in ["top", "left", "right", "bottom", "width", "height", "x", "y"] { rect.properties[key] = .number(0) }
            return .object(rect)
        }
        wrapper.properties["toString"] = native("toString") { _, _ in .string("[object HTMLElement]") }
    }

    // MARK: Document surface

    func installDocumentSurface(_ wrapper: JSObject, _ document: DOMNode) {
        wrapper.nativeGet["documentElement"] = { [self] in nodeValue(ensureHTML(document)) }
        wrapper.nativeGet["body"] = { [self] in nodeValue(ensureSection(document, "body")) }
        wrapper.nativeGet["head"] = { [self] in nodeValue(ensureSection(document, "head")) }
        wrapper.nativeGet["readyState"] = { .string("complete") }
        wrapper.nativeGet["cookie"] = { .string("") }
        wrapper.nativeSet["cookie"] = { _ in }
        wrapper.nativeGet["title"] = {
            .string(document.firstElement(named: "title")?.textContent ?? "")
        }
        wrapper.nativeSet["title"] = { [self] value in
            let title = ensureSection(document, "head").firstElement(named: "title") ?? {
                let node = DOMNode(kind: .element, name: "title")
                ensureSection(document, "head").appendChild(node); return node
            }()
            title.setTextContent(value.toJSString)
        }
        wrapper.nativeGet["location"] = { [self] in locationObject() }
        wrapper.nativeGet["defaultView"] = { [self] in .object(globalObject) }

        wrapper.properties["createElement"] = native("createElement") { [self] args, _ in
            nodeValue(DOMNode(kind: .element, name: (args.first?.toJSString ?? "div").lowercased()))
        }
        wrapper.properties["createTextNode"] = native("createTextNode") { [self] args, _ in
            let node = DOMNode(kind: .text, name: "#text"); node.data = args.first?.toJSString ?? ""
            return nodeValue(node)
        }
        wrapper.properties["createDocumentFragment"] = native("createDocumentFragment") { [self] _, _ in
            nodeValue(DOMNode(kind: .element, name: "#fragment"))
        }
        wrapper.properties["createComment"] = native("createComment") { [self] args, _ in
            let node = DOMNode(kind: .comment, name: "#comment"); node.data = args.first?.toJSString ?? ""
            return nodeValue(node)
        }
        wrapper.properties["getElementById"] = native("getElementById") { [self] args, _ in
            let id = args.first?.toJSString ?? ""
            var found: DOMNode?
            document.forEachElement { if found == nil, $0.attribute("id") == id { found = $0 } }
            return nodeValue(found)
        }
        wrapper.properties["write"] = native("write") { [self] args, _ in
            let html = args.map { $0.toJSString }.joined()
            let target = ensureSection(document, "body")
            for node in HTMLParsing.parseFragment(html) { target.appendChild(node) }
            return .undefined
        }
        wrapper.properties["writeln"] = wrapper.properties["write"]
        wrapper.properties["createEvent"] = native("createEvent") { _, _ in .object(JSObject(className: "Event")) }
        wrapper.properties["createElementNS"] = native("createElementNS") { [self] args, _ in
            nodeValue(DOMNode(kind: .element, name: (args.count > 1 ? args[1].toJSString : "div").lowercased()))
        }
        wrapper.properties["importNode"] = native("importNode") { [self] args, _ in
            guard let source = nodeFromValue(args.first ?? .undefined) else { return .null }
            return nodeValue(clone(source, deep: args.count > 1 && args[1].toBoolean))
        }
        wrapper.properties["adoptNode"] = native("adoptNode") { args, _ in args.first ?? .null }
        wrapper.properties["createRange"] = native("createRange") { [self] _, _ in rangeObject() }
        wrapper.nativeGet["activeElement"] = { [self] in nodeValue(ensureSection(document, "body")) }
    }

    // MARK: DOM helpers

    /// Places `inserted` relative to `reference` per an `insertAdjacent*` position.
    private func place(_ inserted: DOMNode, adjacentTo reference: DOMNode, position: String) {
        switch position {
        case "beforeend": appendInto(reference, inserted)
        case "afterbegin": reference.insertBefore(inserted, reference: reference.children.first)
        case "beforebegin": reference.parent?.insertBefore(inserted, reference: reference)
        case "afterend": reference.parent?.insertBefore(inserted, reference: sibling(reference, offset: 1, elementsOnly: false))
        default: break
        }
    }

    /// A minimal `Range`: enough for the common `createContextualFragment(html)`
    /// DOM-building idiom; geometry/selection methods are no-ops.
    func rangeObject() -> JSValue {
        let range = JSObject(className: "Range")
        range.properties["createContextualFragment"] = native("createContextualFragment") { [self] args, _ in
            let fragment = DOMNode(kind: .element, name: "#fragment")
            for child in HTMLParsing.parseFragment(args.first?.toJSString ?? "") { fragment.appendChild(child) }
            return nodeValue(fragment)
        }
        for noop in ["setStart", "setEnd", "selectNode", "selectNodeContents", "deleteContents", "insertNode", "collapse", "detach"] {
            range.properties[noop] = native(noop) { _, _ in .undefined }
        }
        return .object(range)
    }

    private func appendInto(_ parent: DOMNode, _ child: DOMNode) {
        if child.name == "#fragment" {
            for grandchild in child.children { parent.appendChild(grandchild) }
        } else {
            parent.appendChild(child)
        }
    }

    /// Insert `child` into `parent` before `reference`, spreading a DocumentFragment
    /// into its children rather than inserting the fragment node itself — the sibling
    /// analogue of appendInto, used by prepend/before/after/replaceWith.
    private func insertInto(_ parent: DOMNode, _ child: DOMNode, before reference: DOMNode?) {
        if child.name == "#fragment" {
            for grandchild in child.children { parent.insertBefore(grandchild, reference: reference) }
        } else {
            parent.insertBefore(child, reference: reference)
        }
    }

    private func coerceToNode(_ value: JSValue) -> DOMNode {
        if let node = nodeFromValue(value) { return node }
        let text = DOMNode(kind: .text, name: "#text"); text.data = value.toJSString
        return text
    }

    private func sibling(_ node: DOMNode, offset: Int, elementsOnly: Bool) -> DOMNode? {
        guard let parent = node.parent, let index = parent.children.firstIndex(where: { $0 === node }) else { return nil }
        var i = index + offset
        while parent.children.indices.contains(i) {
            let candidate = parent.children[i]
            if !elementsOnly || candidate.kind == .element { return candidate }
            i += offset
        }
        return nil
    }

    private func isDescendant(_ node: DOMNode, of ancestor: DOMNode) -> Bool {
        var current: DOMNode? = node
        while let candidate = current { if candidate === ancestor { return true }; current = candidate.parent }
        return false
    }

    private func clone(_ node: DOMNode, deep: Bool) -> DOMNode {
        let copy = DOMNode(kind: node.kind, name: node.name)
        copy.attributes = node.attributes
        copy.data = node.data
        if deep { for child in node.children { copy.appendChild(clone(child, deep: true)) } }
        return copy
    }

    func ensureHTML(_ document: DOMNode) -> DOMNode {
        if let html = document.documentElement { return html }
        let html = DOMNode(kind: .element, name: "html"); document.appendChild(html); return html
    }

    func ensureSection(_ document: DOMNode, _ tag: String) -> DOMNode {
        let html = ensureHTML(document)
        if let existing = html.firstElement(named: tag) { return existing }
        let section = DOMNode(kind: .element, name: tag)
        html.appendChild(section)
        return section
    }

    // MARK: style / dataset / classList wrappers

    /// Visibility-relevant CSS properties whose JS writes are reflected into the
    /// element's inline `style` attribute, so `el.style.display = 'none'` makes the
    /// extractor drop the element like any server-set inline style would.

    /// Tag-specific properties for the elements whose content scripts read: table
    /// row/cell collections, select options, textarea/select value, input.checked.
    private func installElementSpecificSurface(_ wrapper: JSObject, _ node: DOMNode) {
        func descendants(_ tag: String) -> [DOMNode] {
            var found: [DOMNode] = []
            node.forEachElement { if $0.name == tag, $0 !== node { found.append($0) } }
            return found
        }
        // Insert a child of `tag` into `container` at `index` (append when out of
        // range), returning it — the shared shape of insertRow/insertCell. The index
        // is clamped, so a huge/non-finite argument can't trap.
        func insert(_ tag: String, into container: DOMNode, at args: [JSValue]) -> JSValue {
            let child = DOMNode(kind: .element, name: tag)
            let existing = container.elementChildren.filter { $0.name == tag }
            let raw = args.first?.toNumber
            let index = (raw?.isFinite == true) ? Int(Swift.max(-1.0, Swift.min(raw!, Double(existing.count)))) : -1
            if index >= 0, index < existing.count { container.insertBefore(child, reference: existing[index]) }
            else { container.appendChild(child) }
            return nodeValue(child)
        }
        switch node.name {
        case "table", "tbody", "thead", "tfoot":
            wrapper.nativeGet["rows"] = { [self] in nodeArray(descendants("tr")) }
            wrapper.properties["insertRow"] = native("insertRow") { [self] args, _ in
                // A table inserts into its tbody when it has one, matching the DOM.
                let container = node.name == "table" ? (node.elementChildren.first { $0.name == "tbody" } ?? node) : node
                return insert("tr", into: container, at: args)
            }
        case "tr":
            wrapper.nativeGet["cells"] = { [self] in nodeArray(node.elementChildren.filter { $0.name == "td" || $0.name == "th" }) }
            wrapper.properties["insertCell"] = native("insertCell") { [self] args, _ in insert("td", into: node, at: args) }
        case "select":
            wrapper.nativeGet["options"] = { [self] in nodeArray(descendants("option")) }
            wrapper.nativeGet["selectedIndex"] = {
                let options = descendants("option")
                if let index = options.firstIndex(where: { $0.attribute("selected") != nil }) { return .number(Double(index)) }
                return .number(options.isEmpty ? -1 : 0)
            }
            wrapper.nativeGet["value"] = {
                let options = descendants("option")
                guard let option = options.first(where: { $0.attribute("selected") != nil }) ?? options.first else { return .string("") }
                return .string(option.attribute("value") ?? option.textContent)
            }
        case "textarea":
            wrapper.nativeGet["value"] = { .string(node.textContent) }
            wrapper.nativeSet["value"] = { node.setTextContent($0.toJSString) }
        case "input":
            // `checked` isn't a reflected attribute; a JS-set value lives in props and
            // wins, otherwise reflect the `checked` attribute.
            wrapper.nativeGet["checked"] = { wrapper.properties["checked"] ?? .boolean(node.attribute("checked") != nil) }
        case "label":
            wrapper.nativeGet["htmlFor"] = { .string(node.attribute("for") ?? "") }
            wrapper.nativeSet["htmlFor"] = { node.setAttribute("for", $0.toJSString) }
        default:
            break
        }
    }

    private func styleObject(for node: DOMNode) -> JSValue {
        func styleMap() -> [(String, String)] {
            (node.attribute("style") ?? "").split(separator: ";").compactMap { declaration in
                let pair = declaration.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { return nil }
                return (pair[0].trimmingCharacters(in: .whitespaces).lowercased(), pair[1].trimmingCharacters(in: .whitespaces))
            }
        }
        func write(_ property: String, _ value: String) {
            var map = styleMap().filter { $0.0 != property.lowercased() }
            if !value.isEmpty { map.append((property.lowercased(), value)) }
            if map.isEmpty { node.removeAttribute("style") }
            else { node.setAttribute("style", map.map { "\($0.0): \($0.1)" }.joined(separator: "; ")) }
        }

        // camelCase → kebab-case (fontSize → font-size; a leading capital becomes a
        // vendor prefix, WebkitTransform → -webkit-transform).
        func kebab(_ name: String) -> String {
            var out = ""
            for ch in name { if ch.isUppercase { out += "-" + ch.lowercased() } else { out.append(ch) } }
            return out
        }
        let object = JSObject(className: "CSSStyleDeclaration")
        object.nativeGet["cssText"] = { .string(node.attribute("style") ?? "") }
        object.nativeSet["cssText"] = { node.setAttribute("style", $0.toJSString) }
        // Any CSS property, camelCase or kebab, backed by the persistent style
        // attribute (a fresh style object is made per `.style` access, so transient
        // storage would be lost). Methods/cssText above resolve before this fallback.
        object.dynamicGet = { key in
            let property = key.contains("-") ? key : kebab(key)
            return .string(styleMap().first { $0.0 == property }?.1 ?? "")
        }
        object.dynamicSet = { key, value in
            write(key.contains("-") ? key : kebab(key), value.toJSString)
            return true
        }
        object.properties["setProperty"] = native("setProperty") { args, _ in
            if args.count >= 2 { write(args[0].toJSString.lowercased(), args[1].toJSString) }
            return .undefined
        }
        object.properties["getPropertyValue"] = native("getPropertyValue") { args, _ in
            .string(styleMap().first { $0.0 == (args.first?.toJSString ?? "").lowercased() }?.1 ?? "")
        }
        object.properties["removeProperty"] = native("removeProperty") { args, _ in
            write((args.first?.toJSString ?? "").lowercased(), ""); return .undefined
        }
        return .object(object)
    }

    private func datasetObject(for node: DOMNode) -> JSValue {
        let object = JSObject(className: "DOMStringMap")
        // Existing data-* attributes populate enumerable keys…
        for attribute in node.attributes where attribute.name.hasPrefix("data-") {
            try? object.set(camelCase(String(attribute.name.dropFirst(5))), .string(attribute.value))
        }
        // …and reads/writes of any key reflect live to the data-* attribute, so
        // `el.dataset.state = 'open'` sets data-state (it was silently lost before).
        object.dynamicGet = { key in node.attribute("data-" + Self.kebabCase(key)).map { .string($0) } }
        object.dynamicSet = { key, value in node.setAttribute("data-" + Self.kebabCase(key), value.toJSString); return true }
        return .object(object)
    }

    /// camelCase → dashed (`userId` → `user-id`) for dataset attribute names.
    private static func kebabCase(_ camel: String) -> String {
        var out = ""
        for character in camel {
            if character.isUppercase { out += "-" + character.lowercased() } else { out.append(character) }
        }
        return out
    }

    private func camelCase(_ dashed: String) -> String {
        let parts = dashed.split(separator: "-")
        guard let first = parts.first else { return dashed }
        return String(first) + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    private func classListObject(for node: DOMNode) -> JSValue {
        let object = JSObject(className: "DOMTokenList")
        func classes() -> [String] { (node.attribute("class") ?? "").split(whereSeparator: { $0 == " " }).map(String.init) }
        func write(_ list: [String]) { node.setAttribute("class", list.joined(separator: " ")) }
        object.properties["add"] = native("add") { args, _ in
            var list = classes()
            for arg in args where !list.contains(arg.toJSString) { list.append(arg.toJSString) }
            write(list); return .undefined
        }
        object.properties["remove"] = native("remove") { args, _ in
            let removing = Set(args.map { $0.toJSString })
            write(classes().filter { !removing.contains($0) }); return .undefined
        }
        object.properties["contains"] = native("contains") { args, _ in .boolean(classes().contains(args.first?.toJSString ?? "")) }
        object.properties["replace"] = native("replace") { args, _ in
            guard args.count >= 2 else { return .boolean(false) }
            var list = classes()
            guard let index = list.firstIndex(of: args[0].toJSString) else { return .boolean(false) }
            list[index] = args[1].toJSString
            var seen = Set<String>()
            write(list.filter { seen.insert($0).inserted }) // ordered set: drop any dup the swap created
            return .boolean(true)
        }
        object.properties["toggle"] = native("toggle") { args, _ in
            let name = args.first?.toJSString ?? ""
            var list = classes()
            let present = list.contains(name)
            // A second argument forces the state: toggle(name, true) always adds,
            // toggle(name, false) always removes. Without it, flip.
            if args.count > 1 {
                let force = args[1].toBoolean
                if force, !present { list.append(name); write(list) }
                if !force, present { list.removeAll { $0 == name }; write(list) }
                return .boolean(force)
            }
            if present { list.removeAll { $0 == name }; write(list); return .boolean(false) }
            list.append(name); write(list); return .boolean(true)
        }
        object.nativeGet["length"] = { .number(Double(classes().count)) }
        object.properties["item"] = native("item") { args, _ in
            let list = classes(); let i = (args.first?.toInt ?? 0)
            return list.indices.contains(i) ? .string(list[i]) : .null
        }
        object.properties["forEach"] = native("forEach") { [self] args, _ in
            guard case let .function(fn) = args.first else { return .undefined }
            for (i, token) in classes().enumerated() {
                _ = try await callValue(.function(fn), [.string(token), .number(Double(i))], this: .undefined, describeCallee: "classList.forEach")
            }
            return .undefined
        }
        // A snapshot of the tokens at access time, so `[...el.classList]` and
        // `for (const c of el.classList)` iterate (via `iterate`). `.classList` is a
        // fresh object each access, so the snapshot reflects the current classes.
        object.properties["__tokens"] = .array(JSArray(classes().map { .string($0) }))
        return .object(object)
    }
}

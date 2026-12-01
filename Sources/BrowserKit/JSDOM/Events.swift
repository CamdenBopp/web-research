// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Events.swift
//  BrowserKit — JSDOM tier
//
//  A working event system: per-node listeners with bubbling, Event/CustomEvent,
//  inline `on<type>` handlers, and custom-element upgrade. Enough that scripts
//  which render in response to events (their own dispatches, clicks, a custom
//  "ready" event, or a connected web component) actually produce content.
//

import Foundation

extension JSInterpreter {
    func addListener(_ fn: JSFunction, type: String, on node: DOMNode, once: Bool = false) {
        // Document lifecycle types feed the event loop's dedicated queues.
        if node.kind == .document {
            if type == "DOMContentLoaded" { dom?.domContentLoadedListeners.append(fn); return }
            if type == "load" || type == "readystatechange" || type == "pageshow" {
                dom?.loadListeners.append(fn); return
            }
        }
        if once { dom?.onceListeners.insert(ObjectIdentifier(fn)) }
        dom?.eventListeners[ObjectIdentifier(node), default: [:]][type, default: []].append(fn)
    }

    func removeListener(_ fn: JSFunction, type: String, on node: DOMNode) {
        dom?.eventListeners[ObjectIdentifier(node)]?[type]?.removeAll { $0 === fn }
    }

    /// Dispatches `event` at `node`, bubbling to ancestors unless stopped. Returns
    /// false if a handler called preventDefault. Handler errors are diagnostics.
    @discardableResult
    func dispatchEvent(_ event: JSValue, on node: DOMNode) async -> Bool {
        guard case let .object(eventObject) = event else { return true }
        let type = eventObject.properties["type"]?.toJSString ?? ""
        let bubbles = eventObject.properties["bubbles"]?.toBoolean ?? false
        eventObject.properties["target"] = nodeValue(node)

        var current: DOMNode? = node
        var depth = 0
        while let target = current, depth < 512 {
            depth += 1
            eventObject.properties["currentTarget"] = nodeValue(target)
            var handlers = dom?.eventListeners[ObjectIdentifier(target)]?[type] ?? []
            if case let .function(inline)? = target.wrapper?.properties["on" + type] { handlers.append(inline) }
            for handler in handlers {
                // A { once: true } listener is removed before it runs, so a re-entrant
                // dispatch of the same type won't fire it again.
                if dom?.onceListeners.contains(ObjectIdentifier(handler)) == true {
                    removeListener(handler, type: type, on: target)
                    dom?.onceListeners.remove(ObjectIdentifier(handler))
                }
                do { _ = try await handler.call([event], nodeValue(target)) }
                catch let thrown as JSThrow { note("in \(type) handler: \(describe(thrown.value))") }
                catch let limit as EvaluationLimitExceeded { note(limit.description); return true }
                catch { note("in \(type) handler: \(error)") }
                if eventObject.properties["__stopped"]?.toBoolean == true { break }
            }
            if !bubbles || eventObject.properties["__stopped"]?.toBoolean == true { break }
            current = target.parent
        }
        return eventObject.properties["__prevented"]?.toBoolean != true
    }

    func makeEvent(type: String, bubbles: Bool, detail: JSValue = .undefined) -> JSValue {
        let event = JSObject(className: "Event")
        event.properties["type"] = .string(type)
        event.properties["bubbles"] = .boolean(bubbles)
        event.properties["cancelable"] = .boolean(true)
        event.properties["detail"] = detail
        event.properties["defaultPrevented"] = .boolean(false)
        event.properties["__stopped"] = .boolean(false)
        event.properties["__prevented"] = .boolean(false)
        event.properties["preventDefault"] = native("preventDefault") { _, this in
            if case let .object(object) = this {
                object.properties["__prevented"] = .boolean(true)
                object.properties["defaultPrevented"] = .boolean(true)
            }
            return .undefined
        }
        let stop = native("stopPropagation") { _, this in
            if case let .object(object) = this { object.properties["__stopped"] = .boolean(true) }
            return .undefined
        }
        event.properties["stopPropagation"] = stop
        event.properties["stopImmediatePropagation"] = stop
        return .object(event)
    }

    // MARK: Custom elements

    /// Instantiates every element whose tag has a registered custom-element class:
    /// gives the element the class prototype, runs the constructor with `this`
    /// bound to the element, then `connectedCallback`. One-shot per element.
    func upgradeCustomElements() async {
        guard let dom, !dom.customElements.isEmpty else { return }
        var pending: [(DOMNode, JSFunction)] = []
        dom.document.forEachElement { node in
            guard let constructor = dom.customElements[node.name] else { return }
            if case .boolean(true)? = node.wrapper?.properties["__upgraded"] { return }
            pending.append((node, constructor))
        }
        for (node, constructor) in pending {
            guard case let .object(wrapper) = nodeValue(node) else { continue }
            wrapper.properties["__upgraded"] = .boolean(true)
            if case let .object(prototype)? = constructor.properties["prototype"] { wrapper.prototype = prototype }
            do {
                _ = try await constructor.call([], .object(wrapper))
                if case let .function(connected) = try wrapper.get("connectedCallback") {
                    _ = try await connected.call([], .object(wrapper))
                }
            } catch let thrown as JSThrow { note("upgrading <\(node.name)>: \(describe(thrown.value))") }
            catch { note("upgrading <\(node.name)>: \(error)") }
        }
    }
}

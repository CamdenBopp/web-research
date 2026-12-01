// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Window.swift
//  BrowserKit — JSDOM tier
//
//  The browser globals: window/self/globalThis, location, navigator, history,
//  local/sessionStorage, timers, fetch/XMLHttpRequest, URL/URLSearchParams,
//  btoa/atob. Plus `installDOM` (wire a parsed document into the interpreter) and
//  the bounded event loop that fires DOMContentLoaded/load and drains timers.
//

import Foundation

extension JSInterpreter {
    /// Wires a parsed document and the browser globals into this interpreter.
    /// `transport` may be nil to deny all network.
    func installDOM(document: DOMNode, baseURL: URL, transport: (any HTTPTransport)?) {
        let environment = DOMEnvironment(document: document, baseURL: baseURL)
        self.dom = environment
        self.transport = transport

        let scope = globalScope
        let documentValue = nodeValue(document)
        scope.declare("document", documentValue)

        // window / self / globalThis all point at the global object.
        let windowValue = JSValue.object(globalObject)
        for alias in ["window", "self", "globalThis", "top", "parent", "frames"] {
            scope.declare(alias, windowValue)
        }
        scope.declare("location", locationObject())
        scope.declare("navigator", navigatorObject())
        scope.declare("history", historyObject())
        scope.declare("localStorage", storageObject(persistent: true))
        scope.declare("sessionStorage", storageObject(persistent: false))
        scope.declare("screen", screenObject())

        installTimers(scope)
        installNetwork(scope)
        installURLGlobals(scope)
        installMiscWindow(scope)
        installComponents(scope)
        installPlatformGlobals(scope)

        // Mirror the globals onto `window` so `window.X` matches bare `X` for the
        // built-ins and browser globals set up here.
        for (name, value) in scope.bindings { globalObject.properties[name] = value }
        globalObject.properties["window"] = windowValue
        globalObject.properties["document"] = documentValue
    }

    // MARK: Event loop

    /// Fires DOMContentLoaded and load, draining microtasks/timers between, all
    /// within the loop-turn budget. A callback that throws becomes a diagnostic.
    func runEventLoop() async {
        resetClock()
        await fire(dom?.domContentLoadedListeners ?? [], label: "DOMContentLoaded")
        await drain()
        await upgradeCustomElements()
        await drain()
        await fire(dom?.loadListeners ?? [], label: "load")
        await drain()
        // Anything still rejected without a handler is a silent failure — surface it.
        for value in unhandledRejections.values {
            note("unhandled promise rejection: \(describe(value))")
        }
        unhandledRejections.removeAll()
    }

    private func fire(_ listeners: [JSFunction], label: String) async {
        for listener in listeners {
            do { _ = try await listener.call([eventObject(type: label)], .object(globalObject)) }
            catch let thrown as JSThrow { note("in \(label): \(describe(thrown.value))") }
            catch let limit as EvaluationLimitExceeded { note(limit.description); return }
            catch { note("in \(label): \(error)") }
        }
    }

    private func drain() async {
        var turns = 0
        while turns < limits.maxEventLoopTurns {
            let task: () async throws -> Void
            if !microtasks.isEmpty { task = microtasks.removeFirst() }
            else if !macrotasks.isEmpty {
                let macro = macrotasks.removeFirst()
                if cancelledTimers.contains(macro.id) { continue } // cancelled timer: drop, don't run
                task = macro.task
            }
            else if fireChangedMutationObservers() { continue } // enqueued observer callbacks
            else { break }
            do { try await task() }
            catch let thrown as JSThrow { note("in async task: \(describeThrow(thrown))") }
            catch let limit as EvaluationLimitExceeded { note(limit.description); return }
            catch { note("in async task: \(error)") }
            turns += 1
        }
        if turns >= limits.maxEventLoopTurns { note("event-loop turn budget (\(limits.maxEventLoopTurns)) reached") }
    }

    private func eventObject(type: String) -> JSValue {
        let event = JSObject(className: "Event")
        event.properties["type"] = .string(type)
        event.properties["target"] = dom.map { nodeValue($0.document) } ?? .undefined
        event.properties["preventDefault"] = native { _, _ in .undefined }
        event.properties["stopPropagation"] = native { _, _ in .undefined }
        return .object(event)
    }

    // MARK: location

    func locationObject() -> JSValue {
        let object = JSObject(className: "Location")
        let url = dom?.baseURL ?? URL(string: "about:blank")!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        object.nativeGet["href"] = { .string(url.absoluteString) }
        object.nativeGet["protocol"] = { .string((components?.scheme).map { $0 + ":" } ?? "") }
        object.nativeGet["host"] = { .string(components?.host.map { host in components?.port.map { "\(host):\($0)" } ?? host } ?? "") }
        object.nativeGet["hostname"] = { .string(components?.host ?? "") }
        object.nativeGet["pathname"] = { .string(url.path.isEmpty ? "/" : url.path) }
        object.nativeGet["search"] = { .string(components?.query.map { "?" + $0 } ?? "") }
        object.nativeGet["hash"] = { .string(components?.fragment.map { "#" + $0 } ?? "") }
        object.nativeGet["origin"] = { .string(components.flatMap { c in c.scheme.flatMap { s in c.host.map { "\(s)://\($0)" } } } ?? "") }
        let record: (JSValue) -> Void = { [weak self] value in self?.dom?.navigations.append(value.toJSString) }
        object.nativeSet["href"] = record
        object.properties["replace"] = native("replace") { args, _ in record(args.first ?? .undefined); return .undefined }
        object.properties["assign"] = native("assign") { args, _ in record(args.first ?? .undefined); return .undefined }
        object.properties["reload"] = native("reload") { _, _ in .undefined }
        object.properties["toString"] = native("toString") { _, _ in .string(url.absoluteString) }
        return .object(object)
    }

    private func navigatorObject() -> JSValue {
        let object = JSObject(className: "Navigator")
        object.properties["userAgent"] = .string(searchBrowserUserAgent)
        object.properties["language"] = .string("en-US")
        object.properties["languages"] = .array(JSArray([.string("en-US"), .string("en")]))
        object.properties["platform"] = .string("MacIntel")
        object.properties["onLine"] = .boolean(true)
        return .object(object)
    }

    private func historyObject() -> JSValue {
        let object = JSObject(className: "History")
        object.properties["pushState"] = native("pushState") { _, _ in .undefined }
        object.properties["replaceState"] = native("replaceState") { _, _ in .undefined }
        object.properties["back"] = native("back") { _, _ in .undefined }
        object.properties["forward"] = native("forward") { _, _ in .undefined }
        object.properties["go"] = native("go") { _, _ in .undefined }
        object.properties["length"] = .number(1)
        return .object(object)
    }

    private func screenObject() -> JSValue {
        let object = JSObject(className: "Screen")
        object.properties["width"] = .number(1280); object.properties["height"] = .number(800)
        object.properties["availWidth"] = .number(1280); object.properties["availHeight"] = .number(800)
        return .object(object)
    }

    private func storageObject(persistent: Bool) -> JSValue {
        let object = JSObject(className: "Storage")
        func store() -> [String: String] { (persistent ? dom?.localStorage : dom?.sessionStorage) ?? [:] }
        func write(_ update: (inout [String: String]) -> Void) {
            if persistent { var s = dom?.localStorage ?? [:]; update(&s); dom?.localStorage = s }
            else { var s = dom?.sessionStorage ?? [:]; update(&s); dom?.sessionStorage = s }
        }
        object.properties["getItem"] = native("getItem") { args, _ in
            store()[args.first?.toJSString ?? ""].map { .string($0) } ?? .null
        }
        object.properties["setItem"] = native("setItem") { args, _ in
            if args.count >= 2 { write { $0[args[0].toJSString] = args[1].toJSString } }
            return .undefined
        }
        object.properties["removeItem"] = native("removeItem") { args, _ in
            write { $0.removeValue(forKey: args.first?.toJSString ?? "") }; return .undefined
        }
        object.properties["clear"] = native("clear") { _, _ in write { $0.removeAll() }; return .undefined }
        object.properties["key"] = native("key") { args, _ in
            let keys = Array(store().keys); let i = (args.first?.toInt ?? 0)
            return keys.indices.contains(i) ? .string(keys[i]) : .null
        }
        object.nativeGet["length"] = { .number(Double(store().count)) }
        // Property access — `localStorage.token` / `localStorage.token = 'x'` — in
        // addition to getItem/setItem. Named methods above win (checked first).
        object.dynamicGet = { key in store()[key].map { .string($0) } }
        object.dynamicSet = { key, value in write { $0[key] = value.toJSString }; return true }
        return .object(object)
    }

    // MARK: Timers

    private func installTimers(_ scope: Scope) {
        // Callbacks are queued and drained by the event loop, not run inline.
        scope.declare("setTimeout", native("setTimeout") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.first else { return .number(0) }
            let extra = args.count > 2 ? Array(args[2...]) : []
            return .number(Double(self.scheduleMacrotask(delay: args.count > 1 ? args[1].toNumber : 0) { _ = try await fn.call(extra, .undefined) }))
        })
        // setInterval runs once here (a self-rescheduling interval would only burn
        // the loop budget); enough to let a poll-then-render bootstrap progress.
        scope.declare("setInterval", native("setInterval") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.first else { return .number(0) }
            return .number(Double(self.scheduleMacrotask(delay: args.count > 1 ? args[1].toNumber : 0) { _ = try await fn.call([], .undefined) }))
        })
        scope.declare("requestAnimationFrame", native("requestAnimationFrame") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.first else { return .number(0) }
            return .number(Double(self.scheduleMacrotask(delay: 0) { _ = try await fn.call([.number(0)], .undefined) }))
        })
        // clear*/cancel* cancel a pending timer by its id, so a cancelled callback
        // never fires (a no-op would let a debounced render run and waste budget).
        for canceller in ["clearTimeout", "clearInterval", "cancelAnimationFrame", "cancelIdleCallback"] {
            scope.declare(canceller, native(canceller) { [weak self] args, _ in
                if let n = args.first?.toNumber, n.isFinite { self?.cancelledTimers.insert(Int(n)) }
                return .undefined
            })
        }
        scope.declare("queueMicrotask", native("queueMicrotask") { [weak self] args, _ in
            if case let .function(fn)? = args.first { self?.microtasks.append { _ = try await fn.call([], .undefined) } }
            return .undefined
        })
    }

    // MARK: fetch / XMLHttpRequest

    private func installNetwork(_ scope: Scope) {
        scope.declare("fetch", native("fetch") { [weak self] args, _ in
            guard let self else { return .undefined }
            return try await self.performFetch(args)
        })
        scope.declare("XMLHttpRequest", .function(JSFunction(name: "XMLHttpRequest", isConstructor: true) { [weak self] _, _ in
            self?.makeXHR() ?? .undefined
        }))
    }

    /// Returns a settled Promise for `fetch(url, options)`. Same-site only and
    /// counted against the network budget; a denied or failed request rejects.
    private func performFetch(_ args: [JSValue]) async throws -> JSValue {
        let urlString = args.first?.toJSString ?? ""
        guard let url = resolveURL(urlString) else {
            return settledPromise(state: "rejected", value: .string("TypeError: invalid fetch URL"))
        }
        guard allowsNetwork(to: url) else {
            note("blocked cross-site or over-budget fetch to \(url.host ?? urlString)")
            return settledPromise(state: "rejected", value: .string("TypeError: fetch blocked"))
        }
        guard let transport else {
            return settledPromise(state: "rejected", value: .string("TypeError: network unavailable"))
        }
        networkCalls += 1
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        if args.count > 1, case let .object(options) = args[1] {
            if case let .string(method)? = try? options.get("method") { request.httpMethod = method.uppercased() }
            if case let .object(headers)? = try? options.get("headers") {
                for key in headers.ownKeys { request.setValue((try? headers.get(key))?.toJSString ?? "", forHTTPHeaderField: key) }
            }
            if let body = try? options.get("body"), !body.isNullish { request.httpBody = Data(body.toJSString.utf8) }
        }
        do {
            let (data, response) = try await transport.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            let text = String(decoding: data, as: UTF8.self)
            var headerFields: [String: String] = [:]
            if let http = response as? HTTPURLResponse {
                for (key, value) in http.allHeaderFields { headerFields[String(describing: key)] = String(describing: value) }
            }
            return settledPromise(state: "fulfilled", value: responseObject(status: status, text: text, url: response.url ?? url, headerFields: headerFields))
        } catch {
            return settledPromise(state: "rejected", value: .string("TypeError: fetch failed"))
        }
    }

    private func responseObject(status: Int, text: String, url: URL, headerFields: [String: String] = [:]) -> JSValue {
        let object = JSObject(className: "Response")
        object.properties["ok"] = .boolean((200..<300).contains(status))
        object.properties["status"] = .number(Double(status))
        object.properties["statusText"] = .string(HTTPURLResponse.localizedString(forStatusCode: status))
        object.properties["url"] = .string(url.absoluteString)
        object.properties["redirected"] = .boolean(false)
        object.properties["text"] = native("text") { [weak self] _, _ in
            self?.settledPromise(state: "fulfilled", value: .string(text)) ?? .string(text)
        }
        object.properties["json"] = native("json") { [weak self] _, _ in
            guard let self else { return .undefined }
            guard let data = text.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                return self.settledPromise(state: "rejected", value: .string("SyntaxError: invalid JSON in response"))
            }
            return self.settledPromise(state: "fulfilled", value: Self.fromFoundation(parsed))
        }
        let headers = JSObject(className: "Headers")
        // Header names are case-insensitive per the Headers spec.
        let lower = Dictionary(headerFields.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first })
        headers.properties["get"] = native("get") { args, _ in
            lower[(args.first?.toJSString ?? "").lowercased()].map { .string($0) } ?? .null
        }
        headers.properties["has"] = native("has") { args, _ in
            .boolean(lower[(args.first?.toJSString ?? "").lowercased()] != nil)
        }
        object.properties["headers"] = .object(headers)
        object.properties["clone"] = native("clone") { _, this in this }
        return .object(object)
    }

    private func makeXHR() -> JSValue {
        let xhr = JSObject(className: "XMLHttpRequest")
        var method = "GET"
        var urlString = ""
        var responseHeaders: [String: String] = [:] // populated on send, keyed lowercase
        xhr.properties["open"] = native("open") { args, _ in
            method = args.first?.toJSString ?? "GET"
            urlString = args.count > 1 ? args[1].toJSString : ""
            return .undefined
        }
        xhr.properties["setRequestHeader"] = native("setRequestHeader") { _, _ in .undefined }
        xhr.properties["send"] = native("send") { [weak self] _, _ in
            guard let self, let url = self.resolveURL(urlString), self.allowsNetwork(to: url), let transport = self.transport else {
                xhr.properties["status"] = .number(0); return .undefined
            }
            self.networkCalls += 1
            var request = URLRequest(url: url, timeoutInterval: 8)
            request.httpMethod = method
            request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await transport.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                if let http = response as? HTTPURLResponse {
                    responseHeaders = [:]
                    for (key, value) in http.allHeaderFields { responseHeaders[String(describing: key).lowercased()] = String(describing: value) }
                }
                xhr.properties["status"] = .number(Double(status))
                xhr.properties["responseText"] = .string(String(decoding: data, as: UTF8.self))
                xhr.properties["readyState"] = .number(4)
                if case let .function(fn)? = xhr.properties["onload"] { _ = try await fn.call([], .undefined) }
                if case let .function(fn)? = xhr.properties["onreadystatechange"] { _ = try await fn.call([], .undefined) }
            } catch {
                xhr.properties["status"] = .number(0)
            }
            return .undefined
        }
        xhr.properties["abort"] = native("abort") { _, _ in .undefined }
        xhr.properties["getResponseHeader"] = native("getResponseHeader") { args, _ in
            responseHeaders[(args.first?.toJSString ?? "").lowercased()].map { .string($0) } ?? .null
        }
        xhr.properties["getAllResponseHeaders"] = native("getAllResponseHeaders") { _, _ in
            .string(responseHeaders.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\r\n"))
        }
        xhr.properties["readyState"] = .number(0)
        xhr.properties["status"] = .number(0)
        xhr.properties["responseText"] = .string("")
        return .object(xhr)
    }

    // MARK: Components, events, observers

    private func installComponents(_ scope: Scope) {
        // Base classes so `class X extends HTMLElement {}` resolves its superclass;
        // constructing one just returns `this` (a no-op host base).
        for base in ["EventTarget", "Node", "Element", "HTMLElement", "HTMLDivElement",
                     "HTMLSpanElement", "HTMLParagraphElement", "HTMLAnchorElement"] {
            let constructor = JSFunction(name: base, isConstructor: true) { _, this in this }
            constructor.properties["prototype"] = .object(JSObject(className: "\(base).prototype"))
            if base == "Node" {
                // Node type constants, for `n.nodeType === Node.ELEMENT_NODE` traversal.
                for (name, value) in [("ELEMENT_NODE", 1), ("TEXT_NODE", 3), ("COMMENT_NODE", 8),
                                      ("DOCUMENT_NODE", 9), ("DOCUMENT_FRAGMENT_NODE", 11)] {
                    constructor.properties[name] = .number(Double(value))
                }
            }
            scope.declare(base, .function(constructor))
        }

        func eventInit(_ args: [JSValue]) -> (bubbles: Bool, detail: JSValue) {
            guard args.count > 1, case let .object(options) = args[1] else { return (false, .undefined) }
            return ((try? options.get("bubbles"))?.toBoolean ?? false, (try? options.get("detail")) ?? .undefined)
        }
        scope.declare("Event", .function(JSFunction(name: "Event", isConstructor: true) { [weak self] args, _ in
            guard let self else { return .undefined }
            let (bubbles, _) = eventInit(args)
            return self.makeEvent(type: args.first?.toJSString ?? "", bubbles: bubbles)
        }))
        scope.declare("CustomEvent", .function(JSFunction(name: "CustomEvent", isConstructor: true) { [weak self] args, _ in
            guard let self else { return .undefined }
            let (bubbles, detail) = eventInit(args)
            return self.makeEvent(type: args.first?.toJSString ?? "", bubbles: bubbles, detail: detail)
        }))

        let registry = JSObject(className: "CustomElementRegistry")
        registry.properties["define"] = native("define") { [weak self] args, _ in
            guard let self, case let .function(constructor)? = args.count > 1 ? args[1] : nil else { return .undefined }
            let name = (args.first?.toJSString ?? "").lowercased()
            if !name.isEmpty { self.dom?.customElements[name] = constructor }
            return .undefined
        }
        registry.properties["get"] = native("get") { [weak self] args, _ in
            guard let self, let constructor = self.dom?.customElements[(args.first?.toJSString ?? "").lowercased()] else { return .undefined }
            return .function(constructor)
        }
        registry.properties["whenDefined"] = native("whenDefined") { [weak self] _, _ in
            self?.settledPromise(state: "fulfilled", value: .undefined) ?? .undefined
        }
        registry.properties["upgrade"] = native("upgrade") { _, _ in .undefined }
        scope.declare("customElements", .object(registry))

        scope.declare("IntersectionObserver", .function(JSFunction(name: "IntersectionObserver", isConstructor: true) { [weak self] args, _ in
            self?.makeIntersectionObserver(args.first) ?? .undefined
        }))
        scope.declare("MutationObserver", .function(JSFunction(name: "MutationObserver", isConstructor: true) { [weak self] args, _ in
            self?.makeMutationObserver(args.first) ?? .undefined
        }))
        for stub in ["ResizeObserver", "PerformanceObserver"] {
            scope.declare(stub, .function(JSFunction(name: stub, isConstructor: true) { _, _ in
                let observer = JSObject(className: stub)
                observer.properties["observe"] = JSValue.function(JSFunction(name: "observe") { _, _ in .undefined })
                observer.properties["unobserve"] = JSValue.function(JSFunction(name: "unobserve") { _, _ in .undefined })
                observer.properties["disconnect"] = JSValue.function(JSFunction(name: "disconnect") { _, _ in .undefined })
                observer.properties["takeRecords"] = JSValue.function(JSFunction(name: "takeRecords") { _, _ in .array(JSArray()) })
                return .object(observer)
            }))
        }
    }

    /// Platform globals vanilla and lightweight-framework code reach for. Missing
    /// ones abort a script at the first call, so breadth here directly buys coverage.
    private func installPlatformGlobals(_ scope: Scope) {
        scope.declare("DOMParser", .function(JSFunction(name: "DOMParser", isConstructor: true) { [weak self] _, _ in
            guard let self else { return .undefined }
            let parser = JSObject(className: "DOMParser")
            parser.properties["parseFromString"] = self.native("parseFromString") { [weak self] args, _ in
                self?.nodeValue(HTMLParsing.parseDocument(args.first?.toJSString ?? "")) ?? .null
            }
            return .object(parser)
        }))

        scope.declare("structuredClone", native("structuredClone") { [weak self] args, _ in
            self?.deepClone(args.first ?? .undefined) ?? .undefined
        })

        let cryptoObject = JSObject(className: "Crypto")
        cryptoObject.properties["randomUUID"] = native("randomUUID") { _, _ in .string(UUID().uuidString.lowercased()) }
        cryptoObject.properties["getRandomValues"] = native("getRandomValues") { args, _ in
            if case let .array(array)? = args.first {
                for index in array.elements.indices { array.elements[index] = .number(Double(UInt8.random(in: 0...255))) }
            }
            return args.first ?? .undefined
        }
        scope.declare("crypto", .object(cryptoObject))

        let performanceObject = JSObject(className: "Performance")
        let origin = Date()
        performanceObject.properties["now"] = native("now") { _, _ in .number(Date().timeIntervalSince(origin) * 1000) }
        performanceObject.properties["timeOrigin"] = .number(origin.timeIntervalSince1970 * 1000)
        for noop in ["mark", "measure", "clearMarks", "clearMeasures"] {
            performanceObject.properties[noop] = native(noop) { _, _ in .undefined }
        }
        performanceObject.properties["getEntriesByType"] = native("getEntriesByType") { _, _ in .array(JSArray()) }
        scope.declare("performance", .object(performanceObject))

        scope.declare("requestIdleCallback", native("requestIdleCallback") { [weak self] args, _ in
            guard let self, case let .function(callback)? = args.first else { return .number(0) }
            return .number(Double(self.scheduleMacrotask(delay: 0) {
                let deadline = JSObject(className: "IdleDeadline")
                deadline.properties["didTimeout"] = .boolean(false)
                deadline.properties["timeRemaining"] = self.native("timeRemaining") { _, _ in .number(50) }
                _ = try await callback.call([.object(deadline)], .undefined)
            }))
        })
        scope.declare("cancelIdleCallback", native("cancelIdleCallback") { _, _ in .undefined })

        scope.declare("AbortController", .function(JSFunction(name: "AbortController", isConstructor: true) { [weak self] _, _ in
            guard let self else { return .undefined }
            let signal = JSObject(className: "AbortSignal")
            signal.properties["aborted"] = .boolean(false)
            signal.properties["addEventListener"] = self.native("addEventListener") { _, _ in .undefined }
            signal.properties["removeEventListener"] = self.native("removeEventListener") { _, _ in .undefined }
            let controller = JSObject(className: "AbortController")
            controller.properties["signal"] = .object(signal)
            controller.properties["abort"] = self.native("abort") { args, _ in
                signal.properties["aborted"] = .boolean(true)
                signal.properties["reason"] = args.first ?? .undefined
                return .undefined
            }
            return .object(controller)
        }))

        scope.declare("TextEncoder", .function(JSFunction(name: "TextEncoder", isConstructor: true) { [weak self] _, _ in
            guard let self else { return .undefined }
            let encoder = JSObject(className: "TextEncoder")
            encoder.properties["encoding"] = .string("utf-8")
            encoder.properties["encode"] = self.native("encode") { args, _ in
                .array(JSArray(Array((args.first?.toJSString ?? "").utf8).map { JSValue.number(Double($0)) }))
            }
            return .object(encoder)
        }))
        scope.declare("TextDecoder", .function(JSFunction(name: "TextDecoder", isConstructor: true) { [weak self] _, _ in
            guard let self else { return .undefined }
            let decoder = JSObject(className: "TextDecoder")
            decoder.properties["encoding"] = .string("utf-8")
            decoder.properties["decode"] = self.native("decode") { args, _ in
                guard case let .array(array)? = args.first else { return .string("") }
                return .string(String(decoding: array.elements.map { UInt8(truncatingIfNeeded: $0.toInt) }, as: UTF8.self))
            }
            return .object(decoder)
        }))

        scope.declare("FormData", .function(JSFunction(name: "FormData", isConstructor: true) { [weak self] _, _ in
            self?.formDataObject() ?? .undefined
        }))
    }

    /// A deep clone for `structuredClone`: data objects and arrays are copied;
    /// host/DOM objects and functions pass through (real JS would throw on those).
    private func deepClone(_ value: JSValue, depth: Int = 0) -> JSValue {
        guard depth < 200 else { return value } // bail on pathological depth / a cycle, no crash
        switch value {
        case let .array(array):
            return .array(JSArray(array.elements.map { deepClone($0, depth: depth + 1) }))
        case let .object(object) where object.host == nil:
            let copy = JSObject(className: object.className)
            for (key, inner) in object.properties { copy.properties[key] = deepClone(inner, depth: depth + 1) }
            return .object(copy)
        default:
            return value
        }
    }

    /// A minimal `FormData` (append/get/getAll/has/delete/entries/forEach) backed by
    /// an ordered list, enough that constructing and populating one doesn't abort.
    private func formDataObject() -> JSValue {
        let form = JSObject(className: "FormData")
        let entries = JSArray()  // each element is a [key, value] pair
        func key(_ pair: JSValue) -> String? { if case let .array(p) = pair { return p.elements.first?.toJSString }; return nil }
        form.properties["append"] = native("append") { args, _ in
            entries.elements.append(.array(JSArray([args.first ?? .undefined, args.count > 1 ? args[1] : .undefined])))
            return .undefined
        }
        form.properties["set"] = native("set") { args, _ in
            let name = args.first?.toJSString ?? ""
            entries.elements.removeAll { key($0) == name }
            entries.elements.append(.array(JSArray([args.first ?? .undefined, args.count > 1 ? args[1] : .undefined])))
            return .undefined
        }
        form.properties["get"] = native("get") { args, _ in
            let name = args.first?.toJSString ?? ""
            for case let .array(pair) in entries.elements where pair.elements.first?.toJSString == name {
                return pair.elements.count > 1 ? pair.elements[1] : .undefined
            }
            return .null
        }
        form.properties["getAll"] = native("getAll") { args, _ in
            let name = args.first?.toJSString ?? ""
            return .array(JSArray(entries.elements.compactMap {
                if case let .array(pair) = $0, pair.elements.first?.toJSString == name { return pair.elements.count > 1 ? pair.elements[1] : .undefined }
                return nil
            }))
        }
        form.properties["has"] = native("has") { args, _ in .boolean(entries.elements.contains { key($0) == args.first?.toJSString }) }
        form.properties["delete"] = native("delete") { args, _ in entries.elements.removeAll { key($0) == args.first?.toJSString }; return .undefined }
        form.properties["entries"] = native("entries") { _, _ in .array(JSArray(entries.elements)) }
        form.properties["forEach"] = native("forEach") { args, _ in
            guard case let .function(callback)? = args.first else { return .undefined }
            for case let .array(pair) in entries.elements {
                _ = try await callback.call([pair.elements.count > 1 ? pair.elements[1] : .undefined, pair.elements.first ?? .undefined], .undefined)
            }
            return .undefined
        }
        return .object(form)
    }

    /// A working MutationObserver: it records the target's subtree signature and,
    /// during the event-loop drain, fires its callback when that signature changes
    /// (bounded by a fire budget so a callback that mutates the target can't loop).
    private func makeMutationObserver(_ callback: JSValue?) -> JSValue {
        let observer = JSObject(className: "MutationObserver")
        let id = ObjectIdentifier(observer)
        observer.properties["observe"] = native("observe") { [weak self] args, _ in
            guard let self, case let .function(cb)? = callback,
                  let target = self.nodeFromValue(args.first ?? .undefined) else { return .undefined }
            self.dom?.mutationObservers.append(MutationObserverState(
                observerID: id, callback: cb, target: target,
                signature: self.subtreeSignature(target), firesLeft: 8))
            return .undefined
        }
        observer.properties["disconnect"] = native("disconnect") { [weak self] _, _ in
            self?.dom?.mutationObservers.removeAll { $0.observerID == id }
            return .undefined
        }
        observer.properties["takeRecords"] = native("takeRecords") { _, _ in .array(JSArray()) }
        observer.properties["unobserve"] = native("unobserve") { _, _ in .undefined }
        return .object(observer)
    }

    /// A cheap signature of a subtree — element count and total text length — used
    /// to detect that a MutationObserver's target changed, without hooking every
    /// mutation method.
    func subtreeSignature(_ node: DOMNode) -> Int {
        var count = 0
        node.forEachElement { _ in count += 1 }
        return count &* 1_000_003 &+ node.textContent.count
    }

    /// Enqueues callbacks for observers whose subtree changed. Returns whether any
    /// fired, so the drain loop knows to keep going.
    func fireChangedMutationObservers() -> Bool {
        guard let dom else { return false }
        var fired = false
        for state in dom.mutationObservers where state.firesLeft > 0 {
            let signature = subtreeSignature(state.target)
            guard signature != state.lastSignature else { continue }
            state.lastSignature = signature
            state.firesLeft -= 1
            fired = true
            let record = JSObject(className: "MutationRecord")
            record.properties["type"] = .string("childList")
            record.properties["target"] = nodeValue(state.target)
            record.properties["addedNodes"] = .array(JSArray())
            record.properties["removedNodes"] = .array(JSArray())
            let callback = state.callback
            let records = JSValue.array(JSArray([.object(record)]))
            microtasks.append { _ = try await callback.call([records, .undefined], .undefined) }
        }
        return fired
    }

    /// An IntersectionObserver that reports its target intersecting exactly once,
    /// so lazy/scroll-triggered content renders during a bounded pass.
    private func makeIntersectionObserver(_ callback: JSValue?) -> JSValue {
        let observer = JSObject(className: "IntersectionObserver")
        observer.properties["observe"] = native("observe") { [weak self] args, this in
            guard let self, case let .function(callbackFn)? = callback, let target = args.first else { return .undefined }
            self.scheduleMacrotask(delay: 0) {
                let entry = JSObject(className: "IntersectionObserverEntry")
                entry.properties["isIntersecting"] = .boolean(true)
                entry.properties["intersectionRatio"] = .number(1)
                entry.properties["target"] = target
                _ = try await callbackFn.call([.array(JSArray([.object(entry)])), this], .undefined)
            }
            return .undefined
        }
        observer.properties["unobserve"] = native("unobserve") { _, _ in .undefined }
        observer.properties["disconnect"] = native("disconnect") { _, _ in .undefined }
        observer.properties["takeRecords"] = native("takeRecords") { _, _ in .array(JSArray()) }
        return .object(observer)
    }

    private func resolveURL(_ string: String) -> URL? {
        if let absolute = URL(string: string), absolute.scheme != nil { return absolute }
        return URL(string: string, relativeTo: dom?.baseURL)?.absoluteURL
    }

    /// Same host or a subdomain of the page's host, http(s), within the call budget.
    private func allowsNetwork(to url: URL) -> Bool {
        guard networkCalls < limits.maxNetworkCalls, let scheme = url.scheme, scheme == "http" || scheme == "https" else { return false }
        guard let base = dom?.baseURL.host, let host = url.host else { return false }
        return host == base || host.hasSuffix("." + base) || base.hasSuffix("." + host)
    }

    // MARK: URL / URLSearchParams / misc

    private func installURLGlobals(_ scope: Scope) {
        scope.declare("URL", .function(JSFunction(name: "URL", isConstructor: true) { [weak self] args, _ in
            self?.urlObject(args) ?? .undefined
        }))
        scope.declare("URLSearchParams", .function(JSFunction(name: "URLSearchParams", isConstructor: true) { [weak self] args, _ in
            self?.searchParamsObject(args.first?.toJSString ?? "") ?? .undefined
        }))
    }

    private func urlObject(_ args: [JSValue]) -> JSValue {
        let raw = args.first?.toJSString ?? ""
        let base = args.count > 1 ? URL(string: args[1].toJSString) : nil
        let url = URL(string: raw, relativeTo: base)?.absoluteURL ?? URL(string: "about:blank")!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let object = JSObject(className: "URL")
        object.properties["href"] = .string(url.absoluteString)
        object.properties["protocol"] = .string((components?.scheme).map { $0 + ":" } ?? "")
        object.properties["hostname"] = .string(components?.host ?? "")
        object.properties["host"] = .string(components?.host ?? "")
        object.properties["pathname"] = .string(url.path)
        object.properties["search"] = .string(components?.query.map { "?" + $0 } ?? "")
        object.properties["hash"] = .string(components?.fragment.map { "#" + $0 } ?? "")
        object.properties["origin"] = .string(components.flatMap { c in c.scheme.flatMap { s in c.host.map { "\(s)://\($0)" } } } ?? "")
        object.properties["searchParams"] = searchParamsObject(components?.query ?? "")
        object.properties["toString"] = native("toString") { _, _ in .string(url.absoluteString) }
        return .object(object)
    }

    private func searchParamsObject(_ query: String) -> JSValue {
        // A leading "?" is stripped, so `new URLSearchParams(location.search)` — the
        // standard SPA-routing pattern, where location.search is "?page=2" — works.
        let query = query.hasPrefix("?") ? String(query.dropFirst()) : query
        var pairs: [(String, String)] = []
        for part in query.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            let key = kv.first.map { String($0).removingPercentEncoding ?? String($0) } ?? ""
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
            if !key.isEmpty { pairs.append((key, value)) }
        }
        let object = JSObject(className: "URLSearchParams")
        object.properties["get"] = native("get") { args, _ in
            let key = args.first?.toJSString ?? ""
            return pairs.first { $0.0 == key }.map { .string($0.1) } ?? .null
        }
        object.properties["getAll"] = native("getAll") { args, _ in
            let key = args.first?.toJSString ?? ""
            return .array(JSArray(pairs.filter { $0.0 == key }.map { .string($0.1) }))
        }
        object.properties["has"] = native("has") { args, _ in
            .boolean(pairs.contains { $0.0 == (args.first?.toJSString ?? "") })
        }
        object.properties["toString"] = native("toString") { _, _ in
            .string(pairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&"))
        }
        return .object(object)
    }

    private func installMiscWindow(_ scope: Scope) {
        scope.declare("getComputedStyle", native("getComputedStyle") { _, _ in
            let style = JSObject(className: "CSSStyleDeclaration")
            style.properties["getPropertyValue"] = JSValue.function(JSFunction(name: "getPropertyValue") { _, _ in .string("") })
            return .object(style)
        })
        scope.declare("matchMedia", native("matchMedia") { args, _ in
            let object = JSObject(className: "MediaQueryList")
            object.properties["matches"] = .boolean(false)
            object.properties["media"] = .string(args.first?.toJSString ?? "")
            object.properties["addListener"] = JSValue.function(JSFunction(name: "addListener") { _, _ in .undefined })
            object.properties["addEventListener"] = JSValue.function(JSFunction(name: "addEventListener") { _, _ in .undefined })
            return .object(object)
        })
        for noop in ["alert", "scrollTo", "scroll", "print", "focus", "blur", "open", "close"] {
            scope.declare(noop, native(noop) { _, _ in .undefined })
        }
        scope.declare("confirm", native("confirm") { _, _ in .boolean(false) })
        scope.declare("prompt", native("prompt") { _, _ in .null })
        // window-level listeners: lifecycle types feed the loop queues, everything
        // else is registered on the document node so window.dispatchEvent reaches it.
        scope.declare("addEventListener", native("addEventListener") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.count > 1 ? args[1] : nil else { return .undefined }
            let type = args.first?.toJSString ?? ""
            switch type {
            case "load", "pageshow": self.dom?.loadListeners.append(fn)
            case "DOMContentLoaded": self.dom?.domContentLoadedListeners.append(fn)
            default: if let document = self.dom?.document { self.addListener(fn, type: type, on: document) }
            }
            return .undefined
        })
        scope.declare("removeEventListener", native("removeEventListener") { [weak self] args, _ in
            guard let self, case let .function(fn)? = args.count > 1 ? args[1] : nil, let document = self.dom?.document else { return .undefined }
            self.removeListener(fn, type: args.first?.toJSString ?? "", on: document)
            return .undefined
        })
        scope.declare("dispatchEvent", native("dispatchEvent") { [weak self] args, _ in
            guard let self, let document = self.dom?.document else { return .boolean(true) }
            return .boolean(await self.dispatchEvent(args.first ?? .undefined, on: document))
        })
        scope.declare("btoa", native("btoa") { args, _ in
            .string(Data((args.first?.toJSString ?? "").utf8).base64EncodedString())
        })
        scope.declare("atob", native("atob") { args, _ in
            guard let data = Data(base64Encoded: args.first?.toJSString ?? "") else { return .string("") }
            return .string(String(decoding: data, as: UTF8.self))
        })
    }
}

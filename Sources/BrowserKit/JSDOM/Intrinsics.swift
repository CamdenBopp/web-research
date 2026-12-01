// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Intrinsics.swift
//  BrowserKit — JSDOM tier
//
//  The global standard library the interpreter installs: console, Math, JSON,
//  Object, Array, Number, String, Date, the URI helpers, a minimal Promise, and
//  Map/Set. Plus `constructBuiltin` for `new Error()`, `new Date()`, etc.
//

import Foundation
import JSToSwiftKit

extension JSInterpreter {
    func installIntrinsics() {
        let scope = globalScope

        // console — captured, not printed (available for diagnostics if needed).
        let console = JSObject(className: "console")
        for level in ["log", "info", "debug", "warn", "error", "trace", "group", "groupEnd", "table", "dir", "assert"] {
            console.properties[level] = native(level) { _, _ in .undefined }
        }
        scope.declare("console", .object(console))

        scope.declare("Math", .object(makeMath()))
        scope.declare("JSON", .object(makeJSON()))
        scope.declare("Object", makeObjectGlobal())
        scope.declare("Array", makeArrayGlobal())
        scope.declare("Number", makeNumberGlobal())
        scope.declare("String", makeStringGlobal())
        scope.declare("Boolean", native("Boolean") { args, _ in .boolean((args.first ?? .undefined).toBoolean) })
        scope.declare("Symbol", makeSymbolGlobal())
        scope.declare("Promise", makePromiseGlobal())
        scope.declare("Date", makeDateGlobal())
        scope.declare("Intl", makeIntl())
        scope.declare("Reflect", makeReflect())

        // Error constructors as first-class values, so `new TypeError(...)`,
        // `e instanceof Error`, and `Error.prototype` all resolve uniformly.
        for errorName in ["Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError"] {
            let constructor = JSFunction(name: errorName, isConstructor: true) { [weak self] args, _ in
                (try self?.constructBuiltin(errorName, args)) ?? .undefined
            }
            constructor.properties["prototype"] = .object(JSObject(className: "\(errorName).prototype"))
            scope.declare(errorName, .function(constructor))
        }

        scope.declare("parseInt", native("parseInt") { args, _ in Self.parseInt(args) })
        scope.declare("parseFloat", native("parseFloat") { args, _ in Self.parseFloat(args.first ?? .undefined) })
        scope.declare("isNaN", native("isNaN") { args, _ in .boolean((args.first ?? .undefined).toNumber.isNaN) })
        scope.declare("isFinite", native("isFinite") { args, _ in .boolean((args.first ?? .undefined).toNumber.isFinite) })
        scope.declare("encodeURIComponent", native { args, _ in .string(Self.percentEncode(args.first?.toJSString ?? "", component: true)) })
        scope.declare("decodeURIComponent", native { args, _ in .string((args.first?.toJSString ?? "").removingPercentEncoding ?? (args.first?.toJSString ?? "")) })
        scope.declare("encodeURI", native { args, _ in .string(Self.percentEncode(args.first?.toJSString ?? "", component: false)) })
        scope.declare("decodeURI", native { args, _ in .string((args.first?.toJSString ?? "").removingPercentEncoding ?? (args.first?.toJSString ?? "")) })

        scope.declare("NaN", .number(.nan))
        scope.declare("Infinity", .number(.infinity))
        scope.declare("undefined", .undefined)
        scope.declare("globalThis", .object(globalObject))

        // queueMicrotask schedules onto the interpreter's microtask queue.
        scope.declare("queueMicrotask", native("queueMicrotask") { [weak self] args, _ in
            if case let .function(fn) = args.first {
                self?.microtasks.append { _ = try await fn.call([], .undefined) }
            }
            return .undefined
        })

        // `Function(argNames…, body)` / `new Function(…)` builds a global-scoped
        // function from source — template engines (doT, lodash.template) compile
        // their templates this way. The body is parsed with the shared front end and
        // run under the same bounded interpreter as any other script.
        scope.declare("Function", native("Function") { [weak self] args, _ in
            guard let self else { return .undefined }
            let bodySource = args.last?.toJSString ?? ""
            let paramSource = args.dropLast().map { $0.toJSString }.joined(separator: ",")
            let paramNames = paramSource.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            do {
                let statements = try Parser.parseStatements(bodySource)
                return .function(self.makeFunction(name: "anonymous",
                                                   parameters: paramNames.map { Parameter(name: $0) },
                                                   body: .block(statements),
                                                   defScope: self.globalScope, isArrow: false))
            } catch {
                throw JSThrow(value: JSInterpreter.jsError("SyntaxError: Function(): \(error)"))
            }
        })

        // `eval(code)` parses and runs the source, returning its completion value
        // (the last expression). Runs in the global scope — enough for the common
        // idioms, especially indirect eval `(0, eval)("this")` for globalThis. A
        // non-string argument returns unchanged, as in JS.
        scope.declare("eval", native("eval") { [weak self] args, _ in
            guard let self, case let .string(code)? = args.first else { return args.first ?? .undefined }
            do {
                return try await self.evalProgramValue(Parser.parseStatements(code), self.globalScope)
            } catch let thrown as JSThrow {
                throw thrown
            } catch {
                throw JSThrow(value: JSInterpreter.jsError("SyntaxError: eval: \(error)"))
            }
        })

        // `RegExp` as a value: `RegExp(p, f)` / `new RegExp(p, f)` build a regex, and
        // `RegExp.prototype.test`/`.exec` resolve (libraries borrow them:
        // `var test = RegExp.prototype.test; test.call(re, str)` — Mustache does this).
        scope.declare("RegExp", native("RegExp") { [weak self] args, _ in
            (try self?.constructBuiltin("RegExp", args)) ?? .undefined
        })

        // Populate each built-in constructor's `.prototype` so the method-borrowing
        // idioms (`Array.prototype.slice.call(arguments, 1)`,
        // `Object.prototype.hasOwnProperty.call(o, k)`) resolve to receiver-generic
        // methods that run against the receiver passed by `.call`/`.apply`.
        for name in ["Object", "Array", "String", "Number", "Boolean", "Function", "RegExp"] {
            guard case let .function(constructor)? = scope.lookup(name) else { continue }
            let prototype = JSObject(className: name)
            prototype.host = GenericPrototype(name)
            constructor.properties["prototype"] = .object(prototype)
        }
    }

    /// Applies a property descriptor to `target`: accessor descriptors (`get`/`set`)
    /// install accessors (so `Object.defineProperty(o, 'x', { get() {…} })` — the
    /// Vue 2 reactivity / computed-property shape — works), else a data `value`.
    static func applyDescriptor(_ target: JSObject, _ key: String, _ descriptor: JSObject) {
        var isAccessor = false
        if case let .function(getter)? = try? descriptor.get("get") { target.accessors[key, default: JSAccessor()].getter = getter; isAccessor = true }
        if case let .function(setter)? = try? descriptor.get("set") { target.accessors[key, default: JSAccessor()].setter = setter; isAccessor = true }
        if !isAccessor, let value = try? descriptor.get("value") { try? target.set(key, value) }
        // A descriptor is non-enumerable unless it explicitly sets `enumerable: true`
        // (the JS default for defineProperty), so `Object.keys` skips it.
        if case let .boolean(true)? = try? descriptor.get("enumerable") { target.nonEnumerable.remove(key) }
        else { target.nonEnumerable.insert(key) }
    }

    // MARK: Reflect (pairs with Proxy)

    /// `Reflect.*` mapped onto the interpreter's member/call machinery — the API a
    /// Proxy handler forwards to (`get(t,k,r){ return Reflect.get(t,k,r) }`).
    private func makeReflect() -> JSValue {
        let reflect = JSObject(className: "Reflect")
        reflect.properties["get"] = native("get") { [self] args, _ in
            try await member(args.first ?? .undefined, args.count > 1 ? args[1].toJSString : "")
        }
        reflect.properties["set"] = native("set") { [self] args, _ in
            guard args.count >= 3 else { return .boolean(false) }
            try await memberSet(args[0], args[1].toJSString, args[2]); return .boolean(true)
        }
        reflect.properties["has"] = native("has") { [self] args, _ in
            .boolean(propertyExists(args.count > 1 ? args[1].toJSString : "", in: args.first ?? .undefined))
        }
        reflect.properties["deleteProperty"] = native("deleteProperty") { args, _ in
            if case let .object(object) = args.first, args.count > 1 { object.deleteOwn(args[1].toJSString) }
            return .boolean(true)
        }
        reflect.properties["ownKeys"] = native("ownKeys") { args, _ in
            if case let .object(object) = args.first { return .array(JSArray(object.allOwnKeys.map { .string($0) })) }
            if case let .array(array) = args.first { return .array(JSArray(array.elements.indices.map { .string(String($0)) } + [.string("length")])) }
            return .array(JSArray())
        }
        reflect.properties["getPrototypeOf"] = native("getPrototypeOf") { args, _ in
            if case let .object(object) = args.first, let prototype = object.prototype { return .object(prototype) }
            return .null
        }
        reflect.properties["defineProperty"] = native("defineProperty") { args, _ in
            guard case let .object(target) = args.first, args.count > 2, case let .object(descriptor) = args[2] else { return .boolean(false) }
            Self.applyDescriptor(target, args[1].toJSString, descriptor)
            return .boolean(true)
        }
        reflect.properties["apply"] = native("apply") { [self] args, _ in
            let this = args.count > 1 ? args[1] : .undefined
            var callArgs: [JSValue] = []
            if args.count > 2, case let .array(array) = args[2] { callArgs = array.elements }
            return try await callValue(args.first ?? .undefined, callArgs, this: this, describeCallee: "Reflect.apply")
        }
        reflect.properties["construct"] = native("construct") { [self] args, _ in
            guard case let .function(fn) = args.first ?? .undefined else {
                throw JSThrow(value: JSInterpreter.jsError("TypeError: Reflect.construct target is not a constructor"))
            }
            var callArgs: [JSValue] = []
            if args.count > 1, case let .array(a) = args[1] { callArgs = a.elements }
            return try await construct(fn, callArgs)
        }
        return .object(reflect)
    }

    // MARK: Intl (minimal, Foundation-backed)

    /// `Intl.NumberFormat` / `Intl.DateTimeFormat` with a working `format()` — enough
    /// that first-party code formatting currency, counts, or dates doesn't abort.
    private func makeIntl() -> JSValue {
        let intl = JSObject(className: "Intl")
        intl.properties["NumberFormat"] = .function(JSFunction(name: "NumberFormat", isConstructor: true) { [self] args, _ in
            let locale = args.first?.toJSString ?? "en-US"
            var style = "decimal", currency = "USD"
            var maximumFractionDigits: Int?
            if args.count > 1, case let .object(options) = args[1] {
                style = (try? options.get("style"))?.toJSString ?? style
                currency = (try? options.get("currency"))?.toJSString ?? currency
                if let digits = try? options.get("maximumFractionDigits"), !digits.isNullish { maximumFractionDigits = digits.toInt }
            }
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: locale.isEmpty ? "en-US" : locale)
            switch style {
            case "currency": formatter.numberStyle = .currency; formatter.currencyCode = currency
            case "percent": formatter.numberStyle = .percent
            default: formatter.numberStyle = .decimal
            }
            if let maximumFractionDigits { formatter.maximumFractionDigits = maximumFractionDigits }
            let object = JSObject(className: "NumberFormat")
            object.properties["format"] = self.native("format") { inner, _ in
                let value = inner.first?.toNumber ?? 0
                return JSValue.string(formatter.string(from: NSNumber(value: value)) ?? String(value))
            }
            object.properties["resolvedOptions"] = self.native("resolvedOptions") { _, _ in
                let resolved = JSObject()
                try? resolved.set("locale", .string(locale))
                try? resolved.set("style", .string(style))
                return .object(resolved)
            }
            return .object(object)
        })
        intl.properties["DateTimeFormat"] = .function(JSFunction(name: "DateTimeFormat", isConstructor: true) { [self] args, _ in
            let locale = args.first?.toJSString ?? "en-US"
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: locale.isEmpty ? "en-US" : locale)
            formatter.dateStyle = .medium
            let object = JSObject(className: "DateTimeFormat")
            object.properties["format"] = self.native("format") { inner, _ in
                let ms = inner.first?.toNumber ?? (Date().timeIntervalSince1970 * 1000)
                return .string(formatter.string(from: Date(timeIntervalSince1970: ms / 1000)))
            }
            object.properties["resolvedOptions"] = self.native("resolvedOptions") { _, _ in
                let resolved = JSObject()
                try? resolved.set("locale", .string(locale))
                return .object(resolved)
            }
            return .object(object)
        })
        intl.properties["RelativeTimeFormat"] = .function(JSFunction(name: "RelativeTimeFormat", isConstructor: true) { [self] args, _ in
            let locale = args.first?.toJSString ?? "en"
            let object = JSObject(className: "RelativeTimeFormat")
            // format(value, unit) → "in N units" / "N units ago" (English). Enough for
            // the common "3 days ago" content pattern; other locales fall back to en.
            object.properties["format"] = self.native("format") { inner, _ in
                let value = inner.first?.toNumber ?? 0
                let unit = inner.count > 1 ? inner[1].toJSString : "second"
                let magnitude = abs(value)
                let unitLabel = magnitude == 1 ? unit : unit + "s"
                if value < 0 { return .string("\(Self.trimmedNumber(magnitude)) \(unitLabel) ago") }
                if value > 0 { return .string("in \(Self.trimmedNumber(magnitude)) \(unitLabel)") }
                return .string("this \(unit)")
            }
            object.properties["resolvedOptions"] = self.native("resolvedOptions") { _, _ in
                let resolved = JSObject(); try? resolved.set("locale", .string(locale)); return .object(resolved)
            }
            return .object(object)
        })
        return .object(intl)
    }

    /// Renders a non-negative number without a trailing ".0" (2.0 → "2", 2.5 → "2.5").
    private static func trimmedNumber(_ value: Double) -> String {
        (value.isFinite && value == value.rounded() && abs(value) < 9_007_199_254_740_992)
            ? String(Int(value)) : JSValue.numberToString(value)
    }

    // MARK: Math

    private func makeMath() -> JSObject {
        let math = JSObject(className: "Math")
        math.properties["PI"] = .number(.pi)
        math.properties["E"] = .number(M_E)
        math.properties["LN2"] = .number(log(2)); math.properties["LN10"] = .number(log(10))
        math.properties["SQRT2"] = .number(2.0.squareRoot())
        func one(_ name: String, _ f: @escaping (Double) -> Double) {
            math.properties[name] = native(name) { args, _ in .number(f((args.first ?? .undefined).toNumber)) }
        }
        // JS Math.round rounds half toward +Infinity (floor(x+0.5)), so round(-2.5)
        // is -2, not Swift's away-from-zero -3.
        one("round") { $0.isFinite ? ($0 + 0.5).rounded(.down) : $0 }; one("floor") { $0.rounded(.down) }; one("ceil") { $0.rounded(.up) }
        one("trunc") { $0.rounded(.towardZero) }; one("abs", abs); one("sqrt") { $0.squareRoot() }
        one("cbrt", cbrt); one("sign") { $0.isNaN ? .nan : ($0 > 0 ? 1 : ($0 < 0 ? -1 : $0)) }
        one("exp", exp); one("log", log); one("log2", log2); one("log10", log10)
        one("sin", sin); one("cos", cos); one("tan", tan); one("atan", atan); one("asin", asin); one("acos", acos)
        math.properties["pow"] = native("pow") { args, _ in .number(pow((args.first ?? .undefined).toNumber, args.count > 1 ? args[1].toNumber : .nan)) }
        math.properties["atan2"] = native("atan2") { args, _ in .number(atan2((args.first ?? .undefined).toNumber, args.count > 1 ? args[1].toNumber : .nan)) }
        math.properties["hypot"] = native("hypot") { args, _ in .number(sqrt(args.reduce(0) { $0 + $1.toNumber * $1.toNumber })) }
        math.properties["max"] = native("max") { args, _ in .number(args.map { $0.toNumber }.max() ?? -.infinity) }
        math.properties["min"] = native("min") { args, _ in .number(args.map { $0.toNumber }.min() ?? .infinity) }
        math.properties["random"] = native("random") { _, _ in .number(Double.random(in: 0..<1)) }
        return math
    }

    // MARK: JSON

    private func makeJSON() -> JSObject {
        let json = JSObject(className: "JSON")
        json.properties["stringify"] = native("stringify") { [self] args, _ in
            let indent: String
            if args.count > 2 {
                if case let .number(spaces) = args[2] { indent = String(repeating: " ", count: Swift.min(10, Swift.max(0, Int(spaces)))) }
                else if case let .string(s) = args[2] { indent = String(s.prefix(10)) }
                else { indent = "" }
            } else { indent = "" }
            // Resolve `toJSON()` first (Date has native handling; user objects — models,
            // moment — serialize via it), then stringify the plain result.
            var seen: Set<ObjectIdentifier> = []
            let resolved = try await resolveToJSON(args.first ?? .undefined, seen: &seen)
            guard let text = try Self.jsonStringify(resolved, indent: indent, current: "") else { return .undefined }
            return .string(text)
        }
        json.properties["parse"] = native("parse") { [self] args, _ in
            let text = args.first?.toJSString ?? ""
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                throw JSThrow(value: JSInterpreter.jsError("SyntaxError: Unexpected token in JSON"))
            }
            let parsed = Self.fromFoundation(object)
            guard case let .function(reviver) = (args.count > 1 ? args[1] : .undefined) else { return parsed }
            // Reviver: walk bottom-up, calling reviver(key, value) with `this` set to
            // the holder; a returned undefined drops the key (per JSON.parse).
            func revive(holder: JSValue, key: String, value: JSValue) async throws -> JSValue {
                switch value {
                case let .array(array):
                    for index in array.elements.indices {
                        array.elements[index] = try await revive(holder: value, key: String(index), value: array.elements[index])
                    }
                case let .object(object):
                    for propertyKey in object.ownKeys {
                        let child = (try? object.get(propertyKey)) ?? .undefined
                        let revived = try await revive(holder: value, key: propertyKey, value: child)
                        if case .undefined = revived { object.deleteOwn(propertyKey) } else { try? object.set(propertyKey, revived) }
                    }
                default: break
                }
                return try await callValue(.function(reviver), [.string(key), value], this: holder, describeCallee: "JSON.parse reviver")
            }
            let root = JSObject(className: "Object")
            try? root.set("", parsed)
            return try await revive(holder: .object(root), key: "", value: parsed)
        }
        return json
    }

    /// Shared cycle/depth tracker for `jsonStringify`, passed by reference so each
    /// recursion frame stays tiny (a growing per-frame `Set` copy made 500 frames
    /// heavy enough to overflow the synchronous stack).
    final class JSONGuard {
        var path: Set<ObjectIdentifier> = []
        var depth = 0
    }

    /// Replaces any object exposing an own `toJSON()` with its result (recursively),
    /// so `JSON.stringify` sees a plain value. `seen` guards cycles — a revisited
    /// object is returned as-is, and `jsonStringify`'s own guard reports the cycle.
    func resolveToJSON(_ value: JSValue, seen: inout Set<ObjectIdentifier>) async throws -> JSValue {
        switch value {
        case let .object(object):
            let id = ObjectIdentifier(object)
            if seen.contains(id) { return value }
            if case let .function(toJSON)? = try? object.get("toJSON") {
                return try await resolveToJSON(try await toJSON.call([], value), seen: &seen)
            }
            seen.insert(id); defer { seen.remove(id) }
            // Rebuild with resolved values, reading properties exactly as jsonStringify
            // does (raw `get`), so only `toJSON` changes the output, nothing else.
            let out = JSObject(className: object.className)
            for key in object.ownKeys {
                if let raw = try? object.get(key) { try? out.set(key, try await resolveToJSON(raw, seen: &seen)) }
            }
            return .object(out)
        case let .array(array):
            let id = ObjectIdentifier(array)
            if seen.contains(id) { return value }
            seen.insert(id); defer { seen.remove(id) }
            var out: [JSValue] = []
            for element in array.elements { out.append(try await resolveToJSON(element, seen: &seen)) }
            return .array(JSArray(out))
        default:
            return value
        }
    }

    static func jsonStringify(_ value: JSValue, indent: String, current: String,
                              guard tracker: JSONGuard = JSONGuard()) throws -> String? {
        // Guard the recursion: a cycle (`o.self = o`) would overflow the stack, as
        // would a pathologically deep structure. Match JS's throw for the cycle.
        // Heavier frames than the other guards (string builders), so a lower cap;
        // real JSON nesting is never this deep.
        if tracker.depth > 100 { throw JSThrow(value: JSInterpreter.jsError("RangeError: JSON.stringify: structure too deep")) }
        switch value {
        case .undefined, .function: return nil
        case .null: return "null"
        case let .boolean(b): return b ? "true" : "false"
        case let .number(n): return n.isFinite ? JSValue.numberToString(n) : "null"
        case let .string(s): return encodeJSONString(s)
        case let .date(ms): return encodeJSONString(JSValue.isoString(ms))
        case .regex: return "{}"
        case let .array(array):
            let id = ObjectIdentifier(array)
            guard !tracker.path.contains(id) else { throw JSThrow(value: JSInterpreter.jsError("TypeError: Converting circular structure to JSON")) }
            if array.elements.isEmpty { return "[]" }
            tracker.path.insert(id); tracker.depth += 1
            defer { tracker.path.remove(id); tracker.depth -= 1 }
            let inner = current + indent
            var items: [String] = []
            for element in array.elements { items.append(try jsonStringify(element, indent: indent, current: inner, guard: tracker) ?? "null") }
            if indent.isEmpty { return "[" + items.joined(separator: ",") + "]" }
            return "[\n" + items.map { inner + $0 }.joined(separator: ",\n") + "\n" + current + "]"
        case let .object(object):
            let id = ObjectIdentifier(object)
            guard !tracker.path.contains(id) else { throw JSThrow(value: JSInterpreter.jsError("TypeError: Converting circular structure to JSON")) }
            tracker.path.insert(id); tracker.depth += 1
            defer { tracker.path.remove(id); tracker.depth -= 1 }
            let inner = current + indent
            var pairs: [String] = []
            for key in object.ownKeys {
                guard let raw = try? object.get(key),
                      let encoded = try jsonStringify(raw, indent: indent, current: inner, guard: tracker) else { continue }
                pairs.append(encodeJSONString(key) + (indent.isEmpty ? ":" : ": ") + encoded)
            }
            if pairs.isEmpty { return "{}" }
            if indent.isEmpty { return "{" + pairs.joined(separator: ",") + "}" }
            return "{\n" + pairs.map { inner + $0 }.joined(separator: ",\n") + "\n" + current + "}"
        }
    }

    private static func encodeJSONString(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 { out += String(format: "\\u%04x", scalar.value) } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    static func fromFoundation(_ object: Any) -> JSValue {
        switch object {
        case is NSNull: return .null
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return .boolean(number.boolValue) }
            return .number(number.doubleValue)
        case let string as String: return .string(string)
        case let array as [Any]: return .array(JSArray(array.map { fromFoundation($0) }))
        case let dictionary as [String: Any]:
            let object = JSObject()
            for (key, value) in dictionary { try? object.set(key, fromFoundation(value)) }
            return .object(object)
        default: return .undefined
        }
    }

    // MARK: Object

    private func makeObjectGlobal() -> JSValue {
        let object = JSFunction(name: "Object") { args, _ in
            if case let .object(o)? = args.first { return .object(o) }
            return .object(JSObject())
        }
        object.properties["keys"] = native("keys") { args, _ in
            guard case let .object(o) = args.first else { return .array(JSArray()) }
            return .array(JSArray(o.ownKeys.map { .string($0) }))
        }
        object.properties["values"] = native("values") { args, _ in
            guard case let .object(o) = args.first else { return .array(JSArray()) }
            return .array(JSArray(o.ownKeys.compactMap { try? o.get($0) }))
        }
        object.properties["entries"] = native("entries") { args, _ in
            guard case let .object(o) = args.first else { return .array(JSArray()) }
            return .array(JSArray(o.ownKeys.map { key in .array(JSArray([.string(key), (try? o.get(key)) ?? .undefined])) }))
        }
        object.properties["assign"] = native("assign") { args, _ in
            guard case let .object(target) = args.first else { return args.first ?? .undefined }
            for source in args.dropFirst() {
                if case let .object(from) = source {
                    for key in from.ownKeys { try target.set(key, try from.get(key)) }
                }
            }
            return .object(target)
        }
        object.properties["freeze"] = native("freeze") { args, _ in
            if case let .object(target) = args.first { target.frozen = true }
            return args.first ?? .undefined
        }
        object.properties["create"] = native("create") { args, _ in
            let proto: JSObject? = { if case let .object(p)? = args.first { return p }; return nil }()
            return .object(JSObject(prototype: proto))
        }
        object.properties["getPrototypeOf"] = native("getPrototypeOf") { args, _ in
            if case let .object(o) = args.first, let proto = o.prototype { return .object(proto) }
            return .null
        }
        object.properties["defineProperty"] = native("defineProperty") { args, _ in
            guard case let .object(target) = args.first, args.count > 2, case let .object(descriptor) = args[2] else { return args.first ?? .undefined }
            Self.applyDescriptor(target, args[1].toJSString, descriptor)
            return .object(target)
        }
        object.properties["fromEntries"] = native("fromEntries") { [self] args, _ in
            let object = JSObject()
            if let entries = try? await iterate(args.first ?? .undefined) {
                for entry in entries {
                    if case let .array(pair) = entry, pair.elements.count >= 2 {
                        try object.set(pair.elements[0].toJSString, pair.elements[1])
                    }
                }
            }
            return .object(object)
        }
        // getOwnPropertyNames includes non-enumerable keys, unlike Object.keys.
        object.properties["getOwnPropertyNames"] = native("getOwnPropertyNames") { args, _ in
            if case let .object(o) = args.first { return .array(JSArray(o.allOwnKeys.map { .string($0) })) }
            if case let .array(a) = args.first { return .array(JSArray(a.elements.indices.map { .string(String($0)) } + [.string("length")])) }
            return .array(JSArray())
        }
        object.properties["groupBy"] = native("groupBy") { [self] args, _ in
            // Object.groupBy(items, fn) → { key: [items…] } (ES2024).
            let items = (try? await iterate(args.first ?? .undefined)) ?? []
            guard case let .function(fn) = (args.count > 1 ? args[1] : .undefined) else { return .object(JSObject()) }
            let result = JSObject()
            for (index, item) in items.enumerated() {
                let key = try await callValue(.function(fn), [item, .number(Double(index))], this: .undefined, describeCallee: "Object.groupBy callback").toJSString
                if case let .array(bucket)? = try? result.get(key) { bucket.elements.append(item) }
                else { try? result.set(key, .array(JSArray([item]))) }
            }
            return .object(result)
        }
        object.properties["hasOwn"] = native("hasOwn") { args, _ in
            guard args.count > 1 else { return .boolean(false) }
            let key = args[1].toJSString
            if case let .object(o) = args.first { return .boolean(o.ownKeys.contains(key)) }
            if case let .array(a) = args.first { return .boolean(Int(key).map { a.elements.indices.contains($0) } ?? (key == "length")) }
            return .boolean(false)
        }
        object.properties["setPrototypeOf"] = native("setPrototypeOf") { args, _ in
            if case let .object(target) = args.first {
                if case let .object(proto)? = (args.count > 1 ? args[1] : nil) { target.prototype = proto } else { target.prototype = nil }
            }
            return args.first ?? .undefined
        }
        object.properties["getOwnPropertyDescriptor"] = native("getOwnPropertyDescriptor") { args, _ in
            guard case let .object(o) = args.first, args.count > 1 else { return .undefined }
            let key = args[1].toJSString
            guard o.ownKeys.contains(key), let value = try? o.get(key) else { return .undefined }
            let descriptor = JSObject()
            try? descriptor.set("value", value)
            try? descriptor.set("writable", .boolean(true))
            try? descriptor.set("enumerable", .boolean(true))
            try? descriptor.set("configurable", .boolean(true))
            return .object(descriptor)
        }
        object.properties["defineProperties"] = native("defineProperties") { args, _ in
            guard case let .object(target) = args.first, args.count > 1, case let .object(descriptors) = args[1] else { return args.first ?? .undefined }
            for key in descriptors.ownKeys {
                if case let .object(descriptor)? = try? descriptors.get(key) { Self.applyDescriptor(target, key, descriptor) }
            }
            return .object(target)
        }
        for passthrough in ["seal", "preventExtensions"] {
            object.properties[passthrough] = native(passthrough) { args, _ in args.first ?? .undefined }
        }
        object.properties["isFrozen"] = native("isFrozen") { args, _ in
            if case let .object(target) = args.first { return .boolean(target.frozen) }
            return .boolean(true) // a primitive is frozen
        }
        for predicate in ["isSealed", "isExtensible"] {
            object.properties[predicate] = native(predicate) { _, _ in .boolean(predicate == "isExtensible") }
        }
        return .function(object)
    }

    // MARK: Array

    /// A pre-sized array for `new Array(n)` / `Array(n)`, rejecting the lengths that
    /// would OOM or trap `Int(_:)` (non-finite, negative, non-integer, or past the
    /// allocation cap) with a RangeError, exactly as real JS does.
    static func presizedArray(_ n: Double) throws -> [JSValue] {
        guard n.isFinite, n >= 0, n == n.rounded(), n <= Double(maxAllocation) else {
            throw JSThrow(value: JSInterpreter.jsError("RangeError: Invalid array length"))
        }
        return Array(repeating: .undefined, count: Int(n))
    }

    private func makeArrayGlobal() -> JSValue {
        let array = JSFunction(name: "Array") { args, _ in
            if args.count == 1, case let .number(n) = args[0] {
                return .array(JSArray(try Self.presizedArray(n)))
            }
            return .array(JSArray(args))
        }
        array.properties["isArray"] = native("isArray") { args, _ in
            if case .array = args.first { return .boolean(true) }; return .boolean(false)
        }
        array.properties["from"] = native("from") { [self] args, _ in
            let source = args.first ?? .undefined
            var elements = (try? await iterate(source)) ?? []
            // Array-like fallback: a non-iterable object with a numeric length,
            // e.g. Array.from({length: 3}, (_, i) => i). Bounded so a hostile
            // length can't blow up memory (the allocation guard also applies).
            if elements.isEmpty, case let .object(obj) = source,
               case let .number(len)? = try? obj.get("length"), len.isFinite, len > 0 {
                let count = len >= 1_000_000 ? 1_000_000 : Swift.max(0, Int(len))
                elements = (0..<count).map { (try? obj.get(String($0))) ?? .undefined }
            }
            guard case let .function(mapper)? = args.count > 1 ? args[1] : nil else { return .array(JSArray(elements)) }
            var out: [JSValue] = []
            for (index, element) in elements.enumerated() {
                out.append(try await mapper.call([element, .number(Double(index))], .undefined))
            }
            return .array(JSArray(out))
        }
        array.properties["of"] = native("of") { args, _ in .array(JSArray(args)) }
        return .function(array)
    }

    // MARK: Number / String / Symbol

    private func makeNumberGlobal() -> JSValue {
        let number = JSFunction(name: "Number") { args, _ in .number((args.first ?? .undefined).toNumber) }
        number.properties["isInteger"] = native { args, _ in
            if case let .number(n) = args.first { return .boolean(n.isFinite && n == n.rounded()) }; return .boolean(false)
        }
        number.properties["isFinite"] = native { args, _ in
            if case let .number(n) = args.first { return .boolean(n.isFinite) }; return .boolean(false)
        }
        number.properties["isNaN"] = native { args, _ in
            if case let .number(n) = args.first { return .boolean(n.isNaN) }; return .boolean(false)
        }
        number.properties["parseFloat"] = native { args, _ in Self.parseFloat(args.first ?? .undefined) }
        number.properties["parseInt"] = native { args, _ in Self.parseInt(args) }
        number.properties["MAX_SAFE_INTEGER"] = .number(9007199254740991)
        number.properties["MIN_SAFE_INTEGER"] = .number(-9007199254740991)
        number.properties["MAX_VALUE"] = .number(.greatestFiniteMagnitude)
        number.properties["EPSILON"] = .number(.ulpOfOne)
        number.properties["POSITIVE_INFINITY"] = .number(.infinity)
        number.properties["NEGATIVE_INFINITY"] = .number(-.infinity)
        number.properties["NaN"] = .number(.nan)
        return .function(number)
    }

    private func makeStringGlobal() -> JSValue {
        let string = JSFunction(name: "String") { args, _ in .string((args.first ?? .undefined).toJSString) }
        string.properties["fromCharCode"] = native("fromCharCode") { args, _ in
            var scalars = String.UnicodeScalarView()
            // ToUint16 per JS, without trapping on huge/non-finite codes: bit-truncate
            // then mask to 16 bits (every 0…0xFFFF value is a valid scalar).
            for arg in args { if let scalar = Unicode.Scalar(UInt32(truncatingIfNeeded: arg.toInt) & 0xFFFF) { scalars.append(scalar) } }
            return .string(String(scalars))
        }
        string.properties["fromCodePoint"] = native("fromCodePoint") { args, _ in
            var scalars = String.UnicodeScalarView()
            for arg in args {
                let n = arg.toNumber
                if n.isFinite, n >= 0, n <= 0x10FFFF, let scalar = Unicode.Scalar(UInt32(n)) { scalars.append(scalar) }
            }
            return .string(String(scalars))
        }
        return .function(string)
    }

    private func makeSymbolGlobal() -> JSValue {
        // A minimal Symbol: callable, returns a unique-ish opaque object. Enough for
        // `Symbol.iterator` guards not to crash; full symbol semantics are out of scope.
        let symbol = JSFunction(name: "Symbol") { args, _ in
            let object = JSObject(className: "Symbol")
            object.properties["description"] = args.first ?? .undefined
            return .object(object)
        }
        symbol.properties["iterator"] = .string("Symbol(Symbol.iterator)")
        symbol.properties["for"] = native("for") { args, _ in .string("Symbol(\(args.first?.toJSString ?? ""))") }
        return .function(symbol)
    }

    // MARK: Date

    private func makeDateGlobal() -> JSValue {
        let date = JSFunction(name: "Date") { _, _ in .string(JSValue.isoString(Date().timeIntervalSince1970 * 1000)) }
        date.properties["now"] = native("now") { _, _ in .number((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
        date.properties["parse"] = native("parse") { args, _ in
            .number(Self.parseDate(args.first?.toJSString ?? "") ?? .nan)
        }
        // `Date.UTC(year, monthIndex, day?, h?, m?, s?, ms?)` → ms since the epoch,
        // in UTC. The common way to build a timezone-stable timestamp.
        date.properties["UTC"] = native("UTC") { args, _ in
            guard !args.isEmpty else { return .number(.nan) }
            let parts = args.map { value -> Int in let n = value.toNumber; return n.isFinite ? Int(n.rounded(.towardZero)) : 0 }
            var components = DateComponents()
            components.year = (parts[0] >= 0 && parts[0] <= 99) ? 1900 + parts[0] : parts[0]
            components.month = (parts.count > 1 ? parts[1] : 0) + 1 // JS months are 0-indexed
            components.day = parts.count > 2 ? parts[2] : 1
            components.hour = parts.count > 3 ? parts[3] : 0
            components.minute = parts.count > 4 ? parts[4] : 0
            components.second = parts.count > 5 ? parts[5] : 0
            var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
            guard let built = utc.date(from: components) else { return .number(.nan) }
            return .number((built.timeIntervalSince1970 * 1000 + Double(parts.count > 6 ? parts[6] : 0)).rounded(.down))
        }
        return .function(date)
    }

    // MARK: Promise (minimal, driven by the microtask queue)

    private func makePromiseGlobal() -> JSValue {
        let promise = JSFunction(name: "Promise", isConstructor: true) { [weak self] args, _ in
            guard let self else { return .undefined }
            return self.makePromise(executor: args.first)
        }
        promise.properties["resolve"] = native("resolve") { [weak self] args, _ in
            self?.settledPromise(state: "fulfilled", value: args.first ?? .undefined) ?? .undefined
        }
        promise.properties["reject"] = native("reject") { [weak self] args, _ in
            self?.settledPromise(state: "rejected", value: args.first ?? .undefined) ?? .undefined
        }
        promise.properties["all"] = native("all") { [weak self] args, _ in
            guard let self else { return .undefined }
            var results: [JSValue] = []
            if let items = try? await self.iterate(args.first ?? .undefined) {
                for item in items { results.append(try await self.resolveAwaited(item)) }
            }
            return self.settledPromise(state: "fulfilled", value: .array(JSArray(results)))
        }
        promise.properties["race"] = native("race") { [weak self] args, _ in
            guard let self else { return .undefined }
            // Settle with the first input to settle. This tier drives promises to
            // completion eagerly, so "first" is the first in iteration order.
            guard let first = (try? await self.iterate(args.first ?? .undefined))?.first else {
                return self.makePromise(executor: nil) // race([]) never settles
            }
            do { return self.settledPromise(state: "fulfilled", value: try await self.resolveAwaited(first)) }
            catch let thrown as JSThrow { return self.settledPromise(state: "rejected", value: thrown.value) }
        }
        promise.properties["any"] = native("any") { [weak self] args, _ in
            guard let self else { return .undefined }
            // The first fulfillment wins; if every input rejects, reject with an
            // AggregateError carrying the collected reasons.
            let items = (try? await self.iterate(args.first ?? .undefined)) ?? []
            var errors: [JSValue] = []
            for item in items {
                do { return self.settledPromise(state: "fulfilled", value: try await self.resolveAwaited(item)) }
                catch let thrown as JSThrow { errors.append(thrown.value) }
                catch { errors.append(JSInterpreter.jsError("\(error)")) }
            }
            let aggregate = JSInterpreter.jsError("AggregateError: All promises were rejected")
            if case let .object(object) = aggregate { object.properties["errors"] = .array(JSArray(errors)) }
            return self.settledPromise(state: "rejected", value: aggregate)
        }
        promise.properties["allSettled"] = native("allSettled") { [weak self] args, _ in
            guard let self else { return .undefined }
            var results: [JSValue] = []
            if let items = try? await self.iterate(args.first ?? .undefined) {
                for item in items {
                    // Each outcome becomes {status:'fulfilled', value} or
                    // {status:'rejected', reason}; the combined promise never rejects.
                    let entry = JSObject(className: "Object")
                    do {
                        let value = try await self.resolveAwaited(item)
                        entry.properties["status"] = .string("fulfilled")
                        entry.properties["value"] = value
                    } catch let thrown as JSThrow {
                        entry.properties["status"] = .string("rejected")
                        entry.properties["reason"] = thrown.value
                    } catch {
                        entry.properties["status"] = .string("rejected")
                        entry.properties["reason"] = JSInterpreter.jsError("\(error)")
                    }
                    results.append(.object(entry))
                }
            }
            return self.settledPromise(state: "fulfilled", value: .array(JSArray(results)))
        }
        // Expose `Promise.prototype` so `Promise.prototype.then` resolves. preact
        // reads `Promise.prototype.then.bind(Promise.resolve())` at load to build its
        // microtask scheduler; without a prototype that threw at load and the whole
        // bundle aborted. The then/catch/finally natives read `this`, so the bound
        // reference works against whatever promise it is later called on.
        let prototype = JSObject(className: "Promise")
        let template = promiseObject()
        for method in ["then", "catch", "finally"] {
            if let fn = template.properties[method] { prototype.properties[method] = fn }
        }
        promise.properties["prototype"] = .object(prototype)
        return .function(promise)
    }

    /// A promise object with `then`/`catch`/`finally`, settled synchronously by
    /// running the executor with `resolve`/`reject`.
    func makePromise(executor: JSValue?) -> JSValue {
        let object = promiseObject()
        if case let .function(fn) = executor {
            let resolve = native("resolve") { [weak self] args, _ in self?.settle(object, "fulfilled", args.first ?? .undefined); return .undefined }
            let reject = native("reject") { [weak self] args, _ in self?.settle(object, "rejected", args.first ?? .undefined); return .undefined }
            microtasks.append { _ = try await fn.call([resolve, reject], .undefined) }
        }
        return .object(object)
    }

    func settledPromise(state: String, value: JSValue) -> JSValue {
        let object = promiseObject()
        settle(object, state, value)
        return .object(object)
    }

    private func promiseObject() -> JSObject {
        let object = JSObject(className: "Promise")
        object.properties["__state"] = .string("pending")
        object.properties["__value"] = .undefined
        object.properties["then"] = native("then") { [weak self] args, this in
            guard let self, case let .object(promise) = this else { return .undefined }
            let onFulfilled = args.first
            let onRejected = args.count > 1 ? args[1] : nil
            let next = self.promiseObject()
            self.unhandledRejections[ObjectIdentifier(promise)] = nil // a handler is attached
            self.microtasks.append { [weak self] in
                guard let self else { return }
                _ = try? await self.resolveAwaited(.object(promise)) // drive settlement
                self.unhandledRejections[ObjectIdentifier(promise)] = nil
                let state = promise.properties["__state"]?.toJSString ?? "fulfilled"
                let value = promise.properties["__value"] ?? .undefined
                do {
                    if state == "rejected" {
                        if case let .function(fn)? = onRejected {
                            // A handler that returns a promise is adopted (flattened).
                            let out = try await self.resolveAwaited(try await fn.call([value], .undefined))
                            self.settle(next, "fulfilled", out)
                        } else {
                            self.settle(next, "rejected", value)
                        }
                    } else {
                        if case let .function(fn)? = onFulfilled {
                            let out = try await self.resolveAwaited(try await fn.call([value], .undefined))
                            self.settle(next, "fulfilled", out)
                        } else {
                            self.settle(next, "fulfilled", value)
                        }
                    }
                } catch let thrown as JSThrow { self.settle(next, "rejected", thrown.value) }
            }
            return .object(next)
        }
        object.properties["catch"] = native("catch") { args, this in
            guard case let .object(promise) = this, case let .function(then)? = try? promise.get("then") else { return .undefined }
            return try await then.call([.undefined, args.first ?? .undefined], this)
        }
        object.properties["finally"] = native("finally") { args, this in
            if case let .function(fn)? = args.first { _ = try? await fn.call([], .undefined) }
            return this
        }
        return object
    }

    private func settle(_ object: JSObject, _ state: String, _ value: JSValue) {
        if object.properties["__state"]?.toJSString != "pending" { return }
        object.properties["__state"] = .string(state)
        object.properties["__value"] = value
        if state == "rejected" { unhandledRejections[ObjectIdentifier(object)] = value }
    }

    // MARK: Built-in constructors (`new X()`)

    /// `new`-able built-ins that need no scope binding. Returns nil when `name`
    /// isn't a recognized built-in (the caller then tries a user constructor).
    func constructBuiltin(_ name: String, _ args: [JSValue]) throws -> JSValue? {
        switch name {
        case "Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError":
            let error = JSObject(className: name)
            error.properties["name"] = .string(name)
            error.properties["message"] = .string(args.first?.toJSString ?? "")
            error.properties["stack"] = .string("\(name): \(args.first?.toJSString ?? "")")
            // ES2022 `new Error(msg, { cause })`.
            if args.count > 1, case let .object(options) = args[1], options.hasOwn("cause") {
                error.properties["cause"] = (try? options.get("cause")) ?? .undefined
            }
            error.properties["toString"] = native("toString") { _, this in
                if case let .object(o) = this {
                    let message = o.properties["message"]?.toJSString ?? ""
                    return .string(message.isEmpty ? name : "\(name): \(message)")
                }
                return .string(name)
            }
            return .object(error)
        case "Date":
            guard let first = args.first else { return .date((Date().timeIntervalSince1970 * 1000).rounded(.down)) }
            // `new Date(year, monthIndex, day?, h?, m?, s?, ms?)` — component form.
            // Computed in UTC to match the getUTC*/get* readers (which use UTC).
            if args.count >= 2 {
                let parts = args.map { value -> Int in
                    let n = value.toNumber
                    return n.isFinite ? Int(n.rounded(.towardZero)) : 0
                }
                var components = DateComponents()
                components.year = (parts[0] >= 0 && parts[0] <= 99) ? 1900 + parts[0] : parts[0] // legacy 2-digit years
                components.month = parts[1] + 1 // JS months are 0-indexed
                components.day = parts.count > 2 ? parts[2] : 1
                components.hour = parts.count > 3 ? parts[3] : 0
                components.minute = parts.count > 4 ? parts[4] : 0
                components.second = parts.count > 5 ? parts[5] : 0
                var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
                guard let date = utc.date(from: components) else { return .date(.nan) }
                let ms = date.timeIntervalSince1970 * 1000 + Double(parts.count > 6 ? parts[6] : 0)
                return .date(ms.rounded(.down))
            }
            if case let .string(text) = first {
                guard let ms = Self.parseDate(text) else { return .date(.nan) }
                return .date(ms)
            }
            return .date(first.toNumber)
        case "Array":
            if args.count == 1, case let .number(n) = args[0] {
                return .array(JSArray(try Self.presizedArray(n)))
            }
            return .array(JSArray(args))
        case "Object":
            if case let .object(o)? = args.first { return .object(o) }
            return .object(JSObject())
        case "RegExp":
            let pattern = args.first?.toJSString ?? ""
            let flags = args.count > 1 ? args[1].toJSString : ""
            return try makeRegex(pattern, flags)
        case "Proxy":
            guard args.count >= 2 else { return args.first ?? .object(JSObject()) }
            let object = JSObject(className: "Proxy")
            object.host = ProxyBox(target: args[0], handler: args[1])
            return .object(object)
        case "Map", "WeakMap":
            return .object(makeMap(args))  // WeakMap: same surface (strong refs; fine for a bounded render)
        case "Set", "WeakSet":
            return .object(makeSet(args))
        case "Promise":
            return makePromise(executor: args.first)
        default:
            return nil
        }
    }

    // MARK: Map / Set (minimal, entry-list backed)

    private func makeMap(_ initial: [JSValue] = []) -> JSObject {
        let map = JSObject(className: "Map")
        let store = MapStore()
        // `new Map([[k, v], …])` / `new Map(otherMap)`.
        if let source = initial.first, !source.isNullish, let pairs = iterateSimple(source) {
            for pair in pairs where { if case let .array(p) = pair { return p.elements.count >= 2 }; return false }() {
                if case let .array(p) = pair { store.set(p.elements[0], p.elements[1], equals: strictEquals) }
            }
        }
        map.nativeGet["size"] = { .number(Double(store.entries.count)) }
        map.properties["set"] = native("set") { [self] args, this in
            store.set(args.first ?? .undefined, args.count > 1 ? args[1] : .undefined, equals: strictEquals)
            return this
        }
        map.properties["get"] = native("get") { [self] args, _ in store.get(args.first ?? .undefined, equals: strictEquals) ?? .undefined }
        map.properties["has"] = native("has") { [self] args, _ in .boolean(store.get(args.first ?? .undefined, equals: strictEquals) != nil) }
        map.properties["delete"] = native("delete") { [self] args, _ in .boolean(store.delete(args.first ?? .undefined, equals: strictEquals)) }
        map.properties["clear"] = native("clear") { _, _ in store.entries.removeAll(); return .undefined }
        map.properties["forEach"] = native("forEach") { args, _ in
            guard case let .function(fn)? = args.first else { return .undefined }
            for entry in store.entries { _ = try await fn.call([entry.value, entry.key], .undefined) }
            return .undefined
        }
        map.properties["keys"] = native("keys") { _, _ in .array(JSArray(store.entries.map { $0.key })) }
        map.properties["values"] = native("values") { _, _ in .array(JSArray(store.entries.map { $0.value })) }
        map.properties["entries"] = native("entries") { _, _ in .array(JSArray(store.entries.map { .array(JSArray([$0.key, $0.value])) })) }
        map.host = store  // lets the interpreter iterate the map (for-of / spread)
        return map
    }

    private func makeSet(_ initial: [JSValue] = []) -> JSObject {
        let set = JSObject(className: "Set")
        let store = MapStore()
        // `new Set([…])` / `new Set(iterable)`.
        if let source = initial.first, !source.isNullish, let values = iterateSimple(source) {
            for value in values { store.set(value, value, equals: strictEquals) }
        }
        set.nativeGet["size"] = { .number(Double(store.entries.count)) }
        set.properties["add"] = native("add") { [self] args, this in
            let value = args.first ?? .undefined
            store.set(value, value, equals: strictEquals); return this
        }
        set.properties["has"] = native("has") { [self] args, _ in .boolean(store.get(args.first ?? .undefined, equals: strictEquals) != nil) }
        set.properties["delete"] = native("delete") { [self] args, _ in .boolean(store.delete(args.first ?? .undefined, equals: strictEquals)) }
        set.properties["clear"] = native("clear") { _, _ in store.entries.removeAll(); return .undefined }
        set.properties["forEach"] = native("forEach") { args, _ in
            guard case let .function(fn)? = args.first else { return .undefined }
            for entry in store.entries { _ = try await fn.call([entry.value, entry.value], .undefined) }
            return .undefined
        }
        set.properties["values"] = native("values") { _, _ in .array(JSArray(store.entries.map { $0.value })) }
        set.properties["keys"] = set.properties["values"]
        set.properties["entries"] = native("entries") { _, _ in .array(JSArray(store.entries.map { .array(JSArray([$0.value, $0.value])) })) }
        set.host = store  // lets the interpreter iterate the set (for-of / spread)
        return set
    }

    // MARK: Numeric parsing / URI helpers

    private static func parseInt(_ args: [JSValue]) -> JSValue {
        var text = (args.first?.toJSString ?? "").trimmingCharacters(in: .whitespaces)
        var radix = args.count > 1 ? args[1].toInt : 10
        if radix == 0 { radix = 10 }
        var negative = false
        if text.hasPrefix("-") { negative = true; text.removeFirst() } else if text.hasPrefix("+") { text.removeFirst() }
        if (radix == 16 || args.count <= 1) && (text.hasPrefix("0x") || text.hasPrefix("0X")) { text.removeFirst(2); radix = 16 }
        guard radix >= 2, radix <= 36 else { return .number(.nan) }
        var digits = ""
        for character in text {
            guard let value = character.hexDigitValue ?? character.wholeNumberValue, value < radix else {
                if let letters = character.lowercased().first?.asciiValue, letters >= 97, Int(letters - 97) + 10 < radix { digits.append(character); continue }
                break
            }
            digits.append(character)
        }
        guard let value = Int(digits, radix: radix) else { return .number(.nan) }
        return .number(Double(negative ? -value : value))
    }

    private static func parseFloat(_ value: JSValue) -> JSValue {
        let text = value.toJSString.trimmingCharacters(in: .whitespaces)
        var prefix = ""
        var seenDot = false, seenE = false
        for (index, character) in text.enumerated() {
            if character.isNumber { prefix.append(character) }
            else if character == "." && !seenDot && !seenE { seenDot = true; prefix.append(character) }
            else if (character == "-" || character == "+") && (index == 0 || prefix.last == "e" || prefix.last == "E") { prefix.append(character) }
            else if (character == "e" || character == "E") && !seenE && !prefix.isEmpty { seenE = true; prefix.append(character) }
            else { break }
        }
        return .number(Double(prefix) ?? .nan)
    }

    private static func percentEncode(_ string: String, component: Bool) -> String {
        let unreserved = component
            ? "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()"
            : "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'();/?:@&=+$,#"
        var allowed = CharacterSet()
        allowed.insert(charactersIn: unreserved)
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? string
    }

    static func parseDate(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date.timeIntervalSince1970 * 1000 }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date.timeIntervalSince1970 * 1000 }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        // Formats common in article bylines, feeds, and HTTP dates, tried in order.
        for pattern in [
            "yyyy-MM-dd", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss",
            "MMMM d, yyyy", "MMM d, yyyy", "MMMM d yyyy", "MMM d yyyy",
            "d MMMM yyyy", "d MMM yyyy", "MMMM d, yyyy h:mm a",
            "yyyy/MM/dd", "MM/dd/yyyy", "M/d/yyyy",
            "EEE, d MMM yyyy HH:mm:ss zzz", "EEE MMM d yyyy",
        ] {
            formatter.dateFormat = pattern
            if let date = formatter.date(from: trimmed) { return date.timeIntervalSince1970 * 1000 }
        }
        return nil
    }
}

/// Backing store for Map/Set: an ordered entry list with value-based lookup.
/// Backing store for Map/Set, stashed on the object's `host` so the interpreter
/// can iterate them (for-of, spread, destructuring) without an async method call.
final class MapStore {
    var entries: [(key: JSValue, value: JSValue)] = []
    func set(_ key: JSValue, _ value: JSValue, equals: (JSValue, JSValue) -> Bool) {
        if let index = entries.firstIndex(where: { equals($0.key, key) }) { entries[index].value = value }
        else { entries.append((key, value)) }
    }
    func get(_ key: JSValue, equals: (JSValue, JSValue) -> Bool) -> JSValue? {
        entries.first(where: { equals($0.key, key) })?.value
    }
    @discardableResult
    func delete(_ key: JSValue, equals: (JSValue, JSValue) -> Bool) -> Bool {
        if let index = entries.firstIndex(where: { equals($0.key, key) }) { entries.remove(at: index); return true }
        return false
    }
}

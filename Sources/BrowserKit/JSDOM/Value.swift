// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Value.swift
//  BrowserKit — JSDOM tier
//
//  The runtime value model for the browser JS interpreter. Unlike the n8n
//  workflow interpreter (whose objects are Swift value types), objects, arrays,
//  and functions here are *reference types* with identity — a DOM is a mutable
//  graph where `el === el`, `node.parentNode` round-trips, and `appendChild`
//  mutates a shared tree. No JavaScriptCore: this is a Swift-native runtime.
//

import Foundation

/// A JavaScript value. Objects/arrays/functions are boxed in reference types so
/// mutation and identity behave as JS (and the DOM) require.
///
/// The value model is `@unchecked Sendable` by design contract, not by internal
/// locking: a render runs entirely within one task (the interpreter and its event
/// loop execute sequentially), so no `JSValue` is ever touched from two threads.
enum JSValue: @unchecked Sendable {
    case undefined
    case null
    case boolean(Bool)
    case number(Double)
    case string(String)
    case object(JSObject)
    case array(JSArray)
    case function(JSFunction)
    /// Milliseconds since the epoch (a `Date`).
    case date(Double)
    case regex(NSRegularExpression, flags: String)
}

/// A JS object: an ordered-ish property bag with a prototype chain. Host objects
/// (document, elements, window) install native accessors so a property read/write
/// runs Swift; user-class instances get their methods from `prototype`.
final class JSObject: @unchecked Sendable {
    var properties: [String: JSValue] = [:]
    /// Insertion order of own string keys, for `Object.keys`/`for…in` fidelity.
    private(set) var keyOrder: [String] = []
    var prototype: JSObject?
    /// A label for diagnostics and coarse `instanceof`-style checks.
    var className: String
    /// Native computed getters (e.g. `element.innerHTML`), checked before `properties`.
    var nativeGet: [String: () throws -> JSValue] = [:]
    /// Native setters (e.g. `element.innerHTML = …`), checked before storing.
    var nativeSet: [String: (JSValue) throws -> Void] = [:]
    /// An opaque host object this wrapper stands for (a DOM node, a storage box).
    /// Kept generic so the value model stays unaware of the DOM layer.
    var host: AnyObject?
    /// Catch-all accessors for dynamic host maps (e.g. `element.dataset.foo`), where
    /// any property name reflects to backing state. Consulted after named native
    /// getters/setters and own properties.
    var dynamicGet: ((String) -> JSValue?)?
    var dynamicSet: ((String, JSValue) -> Bool)?
    /// User-defined `get`/`set` accessors (object literals, class members), keyed
    /// by property name. Invoked with the receiver as `this`, unlike `nativeGet`
    /// (which is capture-based and receiver-free, used by the DOM host).
    var accessors: [String: JSAccessor] = [:]
    /// `Object.freeze` sets this; writes are then silently ignored (non-strict JS).
    var frozen = false
    /// Keys marked non-enumerable via `Object.defineProperty` — hidden from
    /// `Object.keys`/`for-in`/spread/`JSON.stringify`, but still present for
    /// `Object.getOwnPropertyNames` and `hasOwnProperty`.
    var nonEnumerable: Set<String> = []

    /// Finds an accessor for `key` on this object or up its prototype chain.
    func findAccessor(_ key: String) -> JSAccessor? {
        if let accessor = accessors[key] { return accessor }
        var proto = prototype
        while let object = proto {
            if let accessor = object.accessors[key] { return accessor }
            proto = object.prototype
        }
        return nil
    }

    init(className: String = "Object", prototype: JSObject? = nil) {
        self.className = className
        self.prototype = prototype
    }

    /// Own-or-inherited read, honoring native getters and the prototype chain.
    func get(_ key: String) throws -> JSValue {
        if let getter = nativeGet[key] { return try getter() }
        if let value = properties[key] { return value }
        var proto = prototype
        while let object = proto {
            if let getter = object.nativeGet[key] { return try getter() }
            if let value = object.properties[key] { return value }
            proto = object.prototype
        }
        if let dynamicGet, let value = dynamicGet(key) { return value }
        return .undefined
    }

    /// Own write, honoring native setters. Records key order for own keys.
    func set(_ key: String, _ value: JSValue) throws {
        if frozen { return } // Object.freeze: writes are no-ops in non-strict mode
        if let setter = nativeSet[key] { try setter(value); return }
        // A native setter defined on the prototype (rare) still wins.
        var proto = prototype
        while let object = proto {
            if let setter = object.nativeSet[key] { try setter(value); return }
            proto = object.prototype
        }
        if let dynamicSet, dynamicSet(key, value) { return }
        if properties[key] == nil { keyOrder.append(key) }
        properties[key] = value
    }

    func hasOwn(_ key: String) -> Bool {
        properties[key] != nil || nativeGet[key] != nil
    }

    func deleteOwn(_ key: String) {
        if properties.removeValue(forKey: key) != nil {
            keyOrder.removeAll { $0 == key }
        }
    }

    /// Own enumerable string keys in insertion order (native getters included) —
    /// for `Object.keys`/`for-in`/spread/`JSON`. Excludes keys made non-enumerable
    /// via `Object.defineProperty`.
    var ownKeys: [String] {
        var keys = keyOrder.filter { !nonEnumerable.contains($0) }
        for key in nativeGet.keys where !keys.contains(key) { keys.append(key) }
        return keys
    }

    /// All own string keys, including non-enumerable ones — for
    /// `Object.getOwnPropertyNames` / `Reflect.ownKeys` / descriptor lookups.
    var allOwnKeys: [String] {
        var keys = keyOrder
        for key in nativeGet.keys where !keys.contains(key) { keys.append(key) }
        return keys
    }
}

/// A `get`/`set` accessor pair (either may be absent).
struct JSAccessor {
    var getter: JSFunction?
    var setter: JSFunction?
}

/// Backing for a `Proxy`, stashed on the wrapper's `host`. Property get/set/has/
/// delete route through the handler's traps (falling back to the target), which is
/// what reactive frameworks (Vue 3, MobX, Valtio) rely on.
final class ProxyBox {
    let target: JSValue
    let handler: JSValue
    init(target: JSValue, handler: JSValue) { self.target = target; self.handler = handler }
}

/// Marks a built-in constructor's `.prototype` object (`Object.prototype`,
/// `Array.prototype`, …). Reading a method off it yields a receiver-generic native,
/// so the borrowing idioms `Array.prototype.slice.call(arguments, 1)` and
/// `Object.prototype.hasOwnProperty.call(obj, key)` — pervasive in polyfills,
/// libraries, and transpiler output — resolve and run against their real receiver.
final class GenericPrototype {
    let typeName: String
    init(_ typeName: String) { self.typeName = typeName }
}

/// A JS array. Reference-typed and mutable in place, so `arr.push(x)` and
/// `arr[i] = v` are visible through every binding, as in JS.
final class JSArray: @unchecked Sendable {
    var elements: [JSValue]
    /// Named properties an array can carry alongside its elements — e.g. a regex
    /// match result's `.groups` / `.index`. Empty for ordinary arrays.
    var properties: [String: JSValue] = [:]
    init(_ elements: [JSValue] = []) { self.elements = elements }
}

/// A callable. `call` receives its arguments and the `this` binding. Functions
/// carry their own properties (statics, and `prototype` for a class constructor).
final class JSFunction: @unchecked Sendable {
    let name: String
    let call: (_ arguments: [JSValue], _ thisValue: JSValue) async throws -> JSValue
    var properties: [String: JSValue] = [:]
    /// True when this function is a class constructor (drives `new` semantics).
    var isConstructor: Bool = false

    init(name: String = "", isConstructor: Bool = false,
         call: @escaping (_ arguments: [JSValue], _ thisValue: JSValue) async throws -> JSValue) {
        self.name = name
        self.isConstructor = isConstructor
        self.call = call
    }
}

// MARK: - Identity

extension JSValue {
    /// Reference identity for `===` on objects/arrays/functions.
    func sameReference(as other: JSValue) -> Bool {
        switch (self, other) {
        case let (.object(a), .object(b)): return a === b
        case let (.array(a), .array(b)): return a === b
        case let (.function(a), .function(b)): return a === b
        default: return false
        }
    }
}

// MARK: - Pure coercions (no interpreter state needed)

extension JSValue {
    var isNullish: Bool {
        if case .null = self { return true }
        if case .undefined = self { return true }
        return false
    }

    /// `typeof`.
    var typeOf: String {
        switch self {
        case .undefined: return "undefined"
        case .null: return "object" // the famous quirk
        case .boolean: return "boolean"
        case .number: return "number"
        case .string: return "string"
        case .function: return "function"
        case let .object(object): return object.className == "Symbol" ? "symbol" : "object"
        case .array, .date, .regex: return "object"
        }
    }

    var toBoolean: Bool {
        switch self {
        case .undefined, .null: return false
        case let .boolean(value): return value
        case let .number(value): return value != 0 && !value.isNaN
        case let .string(value): return !value.isEmpty
        case .object, .array, .function, .date, .regex: return true
        }
    }

    var toNumber: Double {
        switch self {
        case .undefined: return .nan
        case .null: return 0
        case let .boolean(value): return value ? 1 : 0
        case let .number(value): return value
        case let .date(ms): return ms
        case let .string(value):
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return 0 }
            if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X"),
               let hex = Int(trimmed.dropFirst(2), radix: 16) { return Double(hex) }
            return Double(trimmed) ?? .nan
        case let .array(array):
            if array.elements.isEmpty { return 0 }
            if array.elements.count == 1 { return array.elements[0].toNumber }
            return .nan
        case .object, .function, .regex: return .nan
        }
    }

    /// `toNumber` narrowed to `Int` for indexing/counts, never trapping: `Int(Double)`
    /// crashes on NaN, ±Infinity, and huge-finite values, so a NaN/Infinity index (the
    /// crash real minified code triggers) becomes 0/clamped instead of aborting.
    var toInt: Int {
        let n = toNumber
        guard n.isFinite else { return 0 }
        if n >= 9.0e18 { return .max }
        if n <= -9.0e18 { return .min }
        return Int(n.rounded(.towardZero))
    }

    /// `String(value)` / template coercion. Objects/arrays recurse.
    var toJSString: String { jsString(depth: 0) }

    /// Depth-bounded so a cyclic array (`a.push(a); String(a)`) can't overflow the
    /// stack — a pathological depth yields "" for that element, as JS effectively does.
    private func jsString(depth: Int) -> String {
        if depth > 200 { return "" }
        switch self {
        case .undefined: return "undefined"
        case .null: return "null"
        case let .boolean(value): return value ? "true" : "false"
        case let .number(value): return JSValue.numberToString(value)
        case let .string(value): return value
        case let .array(array):
            return array.elements.map { $0.isNullish ? "" : $0.jsString(depth: depth + 1) }.joined(separator: ",")
        case let .function(fn):
            return "function \(fn.name)() { [native code] }"
        case let .date(ms):
            return JSValue.isoString(ms)
        case let .regex(re, flags):
            return "/\(re.pattern)/\(flags)"
        case let .object(object):
            // An Error-shaped object stringifies as "name: message", like JS.
            if case let .string(message)? = object.properties["message"],
               case let .string(name)? = object.properties["name"] {
                return message.isEmpty ? name : "\(name): \(message)"
            }
            return "[object Object]"
        }
    }

    static func numberToString(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value > 0 ? "Infinity" : "-Infinity" }
        if value == 0 { return "0" } // JavaScript stringifies negative zero as zero.
        // Finite JS numbers can be integral well outside Int64. Converting them
        // to Int64 traps (e.g. JSON.stringify of a page's 1e20 identifier).
        // Expand Swift's shortest decimal instead, using JS's notation cutoffs.
        let negative = value < 0
        let raw = String(abs(value)).lowercased()
        let parts = raw.split(separator: "e", omittingEmptySubsequences: false)
        var mantissa = String(parts[0])
        if mantissa.hasSuffix(".0") { mantissa.removeLast(2) }
        let sign = negative ? "-" : ""
        guard parts.count == 2, let exponent = Int(parts[1]) else { return sign + mantissa }
        if abs(value) >= 1e-6 && abs(value) < 1e21 {
            let components = mantissa.split(separator: ".", omittingEmptySubsequences: false)
            let digits = components.joined()
            let point = components[0].count + exponent
            if point <= 0 { return sign + "0." + String(repeating: "0", count: -point) + digits }
            if point >= digits.count { return sign + digits + String(repeating: "0", count: point - digits.count) }
            let split = digits.index(digits.startIndex, offsetBy: point)
            return sign + digits[..<split] + "." + digits[split...]
        }
        return sign + mantissa + "e" + (exponent >= 0 ? "+" : "") + String(exponent)
    }

    /// ISO-8601 string for a `Date` value (UTC), matching JS `Date.toISOString`.
    static func isoString(_ ms: Double) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: Date(timeIntervalSince1970: ms / 1000))
    }
}

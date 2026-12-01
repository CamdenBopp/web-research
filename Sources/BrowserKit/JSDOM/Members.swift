// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Members.swift
//  BrowserKit — JSDOM tier
//
//  Property/index access and the built-in method tables (array, string, number,
//  date, regex, function). Mutating array methods change the array in place, so
//  the effect is visible through every binding, as in JS.
//

import Foundation
import JSToSwiftKit

extension JSInterpreter {
    /// Wraps a Swift closure as a callable JS value.
    func native(_ name: String = "",
                _ body: @escaping (_ arguments: [JSValue], _ thisValue: JSValue) async throws -> JSValue) -> JSValue {
        .function(JSFunction(name: name, call: body))
    }

    // MARK: Member get / set

    func member(_ base: JSValue, _ property: String) async throws -> JSValue {
        switch base {
        case .undefined:
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Cannot read properties of undefined (reading '\(property)')"))
        case .null:
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Cannot read properties of null (reading '\(property)')"))
        case let .object(object):
            if let box = object.host as? ProxyBox { return try await proxyGet(box, property, receiver: base) }
            if let generic = object.host as? GenericPrototype { return genericPrototypeMember(generic.typeName, property) }
            if let getter = object.findAccessor(property)?.getter { return try await getter.call([], .object(object)) }
            let value = try object.get(property)
            // A plain object inherits the Object.prototype methods, so `o.hasOwnProperty(k)`
            // and `o.toString()` work on a bare `{}` (only when the object lacks its own).
            if case .undefined = value, Self.objectPrototypeMethods.contains(property) {
                return genericPrototypeMember("Object", property)
            }
            return value
        case let .array(array): return arrayMember(array, property)
        case let .string(string): return stringMember(string, property)
        case let .number(number): return numberMember(number, property)
        case let .boolean(value): return booleanMember(value, property)
        case let .date(ms): return dateMember(ms, property)
        case let .regex(re, flags): return regexMember(re, flags, property)
        case let .function(fn): return functionMember(fn, property)
        }
    }

    /// A method read off a built-in constructor's `.prototype` (e.g.
    /// `Array.prototype.slice`, `Object.prototype.hasOwnProperty`). It reads its
    /// receiver from `this` at call time. `hasOwnProperty` is implemented directly
    /// (a plain object's methods live on the prototype, so it cannot be delegated);
    /// every other method dispatches to the receiver's own member table, so
    /// `Array.prototype.slice.call(arguments, 1)` runs slice against `arguments`.
    func genericPrototypeMember(_ typeName: String, _ property: String) -> JSValue {
        if property == "hasOwnProperty" {
            return native("hasOwnProperty") { args, this in
                let key = args.first?.toJSString ?? ""
                switch this {
                case let .object(object): return .boolean(object.hasOwn(key))
                case let .array(array):
                    if key == "length" { return .boolean(true) }
                    if let index = Int(key) { return .boolean(index >= 0 && index < array.elements.count) }
                    return .boolean(false)
                default: return .boolean(false)
                }
            }
        }
        // `Object.prototype.toString.call(x)` is the standard type probe, expected to
        // return `[object Array]` / `[object Object]` / … — libraries slice out the
        // tag to branch on. (Array/Number/etc. keep their own toString via delegation.)
        if typeName == "Object", property == "toString" {
            return native("toString") { _, this in .string("[object \(Self.internalClassTag(this))]") }
        }
        if property == "valueOf" {
            return native("valueOf") { _, this in this }
        }
        if property == "isPrototypeOf" {
            return native("isPrototypeOf") { _, _ in .boolean(false) } // prototype chains aren't modeled
        }
        if property == "propertyIsEnumerable" {
            return native("propertyIsEnumerable") { args, this in
                guard case let .object(object) = this else { return .boolean(false) }
                return .boolean(object.hasOwn(args.first?.toJSString ?? ""))
            }
        }
        return native(property) { [self] args, this in
            let bound = try await member(this, property)
            return try await callValue(bound, args, this: this, describeCallee: property)
        }
    }

    /// The `Object.prototype` methods every plain object inherits, so
    /// `obj.hasOwnProperty(k)` / `obj.toString()` resolve even on a bare `{}`.
    static let objectPrototypeMethods: Set<String> = [
        "hasOwnProperty", "toString", "valueOf", "isPrototypeOf", "propertyIsEnumerable",
    ]

    /// The internal `[[Class]]` tag used by `Object.prototype.toString`.
    static func internalClassTag(_ value: JSValue) -> String {
        switch value {
        case .undefined: return "Undefined"
        case .null: return "Null"
        case .array: return "Array"
        case .string: return "String"
        case .number: return "Number"
        case .boolean: return "Boolean"
        case .function: return "Function"
        case .date: return "Date"
        case .regex: return "RegExp"
        case .object: return "Object"
        }
    }

    /// `proxy[key]` / `proxy.key`: the handler's `get` trap, else the target.
    private func proxyGet(_ box: ProxyBox, _ key: String, receiver: JSValue) async throws -> JSValue {
        if case let .object(handler) = box.handler, case let .function(trap) = try handler.get("get") {
            return try await trap.call([box.target, .string(key), receiver], box.handler)
        }
        return try await member(box.target, key)
    }

    /// `proxy[key] = v`: the handler's `set` trap, else write through to the target.
    private func proxySet(_ box: ProxyBox, _ key: String, _ value: JSValue, receiver: JSValue) async throws {
        if case let .object(handler) = box.handler, case let .function(trap) = try handler.get("set") {
            _ = try await trap.call([box.target, .string(key), value, receiver], box.handler)
            return
        }
        try await memberSet(box.target, key, value)
    }

    func memberSet(_ base: JSValue, _ property: String, _ value: JSValue) async throws {
        switch base {
        case let .object(object):
            if let box = object.host as? ProxyBox { try await proxySet(box, property, value, receiver: base); return }
            if let setter = object.findAccessor(property)?.setter { _ = try await setter.call([value], .object(object)); return }
            try object.set(property, value)
        case let .array(array):
            if property == "length" {
                resize(array, to: max(0, Int(value.toNumber.isFinite ? value.toNumber : 0)))
            } else if let index = Int(property), index >= 0 {
                grow(array, toInclude: index); if index < array.elements.count { array.elements[index] = value }
            }
        case let .function(fn):
            // Functions carry properties: `X.prototype = …`, static methods, config
            // flags. Frameworks set these constantly, so this must not be a no-op.
            fn.properties[property] = value
        case let .regex(re, _):
            if property == "lastIndex" {
                regexLastIndex[ObjectIdentifier(re)] = Swift.max(0, Int(value.toNumber.isFinite ? value.toNumber : 0))
            }
        case .undefined, .null:
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Cannot set properties of \(base.typeOf) (setting '\(property)')"))
        default:
            break // assigning to a property of a primitive is a no-op
        }
    }

    func indexGet(_ base: JSValue, _ key: JSValue) async throws -> JSValue {
        switch base {
        case let .array(array):
            if let index = arrayIndex(key) { return array.elements.indices.contains(index) ? array.elements[index] : .undefined }
            return arrayMember(array, key.toJSString)
        case let .string(string):
            if let index = arrayIndex(key), index >= 0 {
                let characters = Array(string)
                return characters.indices.contains(index) ? .string(String(characters[index])) : .undefined
            }
            return stringMember(string, key.toJSString)
        case let .object(object):
            if let box = object.host as? ProxyBox { return try await proxyGet(box, key.toJSString, receiver: base) }
            return try object.get(key.toJSString)
        case .undefined, .null:
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Cannot read properties of \(base.typeOf) (reading '\(key.toJSString)')"))
        default:
            return try await member(base, key.toJSString)
        }
    }

    func indexSet(_ base: JSValue, _ key: JSValue, _ value: JSValue) async throws {
        switch base {
        case let .array(array):
            if let index = arrayIndex(key), index >= 0 {
                grow(array, toInclude: index); if index < array.elements.count { array.elements[index] = value }
            } else {
                try await memberSet(base, key.toJSString, value)
            }
        case let .object(object):
            if let box = object.host as? ProxyBox { try await proxySet(box, key.toJSString, value, receiver: base); return }
            try object.set(key.toJSString, value)
        case .undefined, .null:
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Cannot set properties of \(base.typeOf) (setting '\(key.toJSString)')"))
        default:
            break
        }
    }

    private func arrayIndex(_ key: JSValue) -> Int? {
        switch key {
        case let .number(n): return (n.isFinite && n >= 0 && n == n.rounded()) ? Int(n) : nil
        case let .string(s): return Int(s)
        default: return nil
        }
    }

    private func grow(_ array: JSArray, toInclude index: Int) {
        // Cap dense growth so a pathological sparse index (`a[1e9] = x`) can't try to
        // allocate gigabytes and OOM the host; the element past the cap is dropped.
        guard index < Self.maxAllocation else { return }
        while array.elements.count <= index { array.elements.append(.undefined) }
    }

    private func resize(_ array: JSArray, to count: Int) {
        if count < array.elements.count { array.elements.removeLast(array.elements.count - count) }
        else {
            // Cap dense growth from a `length` assignment so `a.length = 1e12` can't
            // try to allocate terabytes and OOM the host (our arrays aren't sparse).
            let capped = Swift.min(count, Self.maxAllocation)
            while array.elements.count < capped { array.elements.append(.undefined) }
        }
    }

    // MARK: Array methods

    func arrayMember(_ array: JSArray, _ property: String) -> JSValue {
        switch property {
        case "length": return .number(Double(array.elements.count))
        case "push": return native("push") { args, _ in array.elements.append(contentsOf: args); return .number(Double(array.elements.count)) }
        case "pop": return native("pop") { _, _ in array.elements.isEmpty ? .undefined : array.elements.removeLast() }
        case "shift": return native("shift") { _, _ in array.elements.isEmpty ? .undefined : array.elements.removeFirst() }
        case "unshift": return native("unshift") { args, _ in array.elements.insert(contentsOf: args, at: 0); return .number(Double(array.elements.count)) }
        case "concat": return native("concat") { args, _ in
            var out = array.elements
            for arg in args {
                if case let .array(other) = arg { out.append(contentsOf: other.elements) } else { out.append(arg) }
            }
            return .array(JSArray(out))
        }
        case "join": return native("join") { args, _ in
            let separator = args.first.map { $0.isNullish ? "," : $0.toJSString } ?? ","
            return .string(array.elements.map { $0.isNullish ? "" : $0.toJSString }.joined(separator: separator))
        }
        case "slice": return native("slice") { [self] args, this in
            // Honor an explicit receiver: `Array.prototype.slice.call(arguments, 2)`
            // (preact and much generic code use this to turn `arguments`/array-likes
            // into a real array). A normal `arr.slice()` passes `this === arr`, so
            // reading `this` when it is an array is correct in both cases; fall back
            // to the array the method was read from when no array `this` is given.
            let target = { if case let .array(a) = this { return a } else { return array } }()
            let (start, end) = sliceBounds(count: target.elements.count, args: args)
            return .array(JSArray(Array(target.elements[start..<end])))
        }
        case "splice": return native("splice") { args, _ in
            let count = array.elements.count
            var start = args.first.map { $0.toInt } ?? 0
            if start < 0 { start = Swift.max(0, count + start) }
            start = Swift.min(start, count)
            let deleteCount = args.count > 1 ? Swift.max(0, Swift.min(args[1].toInt, count - start)) : count - start
            let removed = Array(array.elements[start..<(start + deleteCount)])
            let insertion = args.count > 2 ? Array(args[2...]) : []
            array.elements.replaceSubrange(start..<(start + deleteCount), with: insertion)
            return .array(JSArray(removed))
        }
        case "indexOf": return native("indexOf") { [self] args, _ in
            let target = args.first ?? .undefined
            // Optional fromIndex (negative counts from the end), clamp-safe.
            var start = 0
            if args.count > 1 {
                let raw = args[1].toNumber
                if raw.isFinite {
                    let count = array.elements.count
                    let clamped = Swift.max(Double(-count), Swift.min(raw, Double(count)))
                    start = Int(clamped); if start < 0 { start = Swift.max(0, count + start) }
                }
            }
            guard start < array.elements.count else { return .number(-1) }
            let found = array.elements[start...].firstIndex { strictEquals($0, target) }
            return .number(Double(found ?? -1))
        }
        case "lastIndexOf": return native("lastIndexOf") { [self] args, _ in
            let target = args.first ?? .undefined
            return .number(Double(array.elements.lastIndex { strictEquals($0, target) } ?? -1))
        }
        case "includes": return native("includes") { [self] args, _ in
            let target = args.first ?? .undefined
            // Optional fromIndex (negative counts from the end), like Array.includes.
            // Clamp to the array's bounds before Int() so a huge finite index (1e300)
            // can't trap.
            var start = 0
            if args.count > 1 {
                let raw = args[1].toNumber
                if raw.isFinite {
                    let count = array.elements.count
                    let clamped = Swift.max(Double(-count), Swift.min(raw, Double(count)))
                    start = Int(clamped); if start < 0 { start = Swift.max(0, count + start) }
                }
            }
            guard start < array.elements.count else { return .boolean(false) }
            // `includes` uses SameValueZero, so it finds NaN (unlike `indexOf`/`===`).
            return .boolean(array.elements[start...].contains { element in
                if case let .number(a) = element, case let .number(b) = target, a.isNaN, b.isNaN { return true }
                return strictEquals(element, target)
            })
        }
        case "at": return native("at") { args, _ in
            var index = args.first.map { $0.toInt } ?? 0
            if index < 0 { index += array.elements.count }
            return array.elements.indices.contains(index) ? array.elements[index] : .undefined
        }
        case "reverse": return native("reverse") { _, _ in array.elements.reverse(); return .array(array) }
        case "fill": return native("fill") { args, _ in
            let value = args.first ?? .undefined
            // Optional [start, end) range (negative counts from the end), clamp-safe.
            let count = array.elements.count
            let start = args.count > 1 ? Self.clampIndex(negativeAware: args[1].toNumber, count) : 0
            let end = args.count > 2 ? Self.clampIndex(negativeAware: args[2].toNumber, count) : count
            if start < end { for i in start..<end { array.elements[i] = value } }
            return .array(array)
        }
        case "copyWithin": return native("copyWithin") { args, _ in
            // Copy the [start,end) slice to `target`, in place (negative-aware, clamp-safe).
            let count = array.elements.count
            let target = Self.clampIndex(negativeAware: args.first?.toNumber ?? 0, count)
            let start = args.count > 1 ? Self.clampIndex(negativeAware: args[1].toNumber, count) : 0
            let end = args.count > 2 ? Self.clampIndex(negativeAware: args[2].toNumber, count) : count
            if start < end, target < count {
                let slice = Array(array.elements[start..<end])
                for (offset, value) in slice.enumerated() where target + offset < count {
                    array.elements[target + offset] = value
                }
            }
            return .array(array)
        }
        case "flat": return native("flat") { args, _ in
            // Honor the depth (default 1); Infinity caps at 128 (avoids the Int trap
            // and deep-recursion overflow while covering any real nesting).
            let raw = args.first?.toNumber ?? 1
            let depth = raw.isFinite ? Swift.max(0, Swift.min(Int(raw), 128)) : 128
            func flatten(_ elements: [JSValue], _ remaining: Int) -> [JSValue] {
                var out: [JSValue] = []
                for element in elements {
                    if remaining > 0, case let .array(inner) = element { out.append(contentsOf: flatten(inner.elements, remaining - 1)) }
                    else { out.append(element) }
                }
                return out
            }
            return .array(JSArray(flatten(array.elements, depth)))
        }
        case "map": return native("map") { [self] args, _ in
            let fn = args.first ?? .undefined
            var out: [JSValue] = []
            for (index, element) in array.elements.enumerated() {
                out.append(try await callValue(fn, [element, .number(Double(index)), .array(array)], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "map callback"))
            }
            return .array(JSArray(out))
        }
        case "flatMap": return native("flatMap") { [self] args, _ in
            // map, then flatten one level — each callback result that is an array
            // is spread into the output (matching Array.prototype.flatMap).
            let fn = args.first ?? .undefined
            var out: [JSValue] = []
            for (index, element) in array.elements.enumerated() {
                let mapped = try await callValue(fn, [element, .number(Double(index)), .array(array)], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "flatMap callback")
                if case let .array(inner) = mapped { out.append(contentsOf: inner.elements) } else { out.append(mapped) }
            }
            return .array(JSArray(out))
        }
        case "filter": return native("filter") { [self] args, _ in
            let fn = args.first ?? .undefined
            var out: [JSValue] = []
            for (index, element) in array.elements.enumerated() where try await callValue(fn, [element, .number(Double(index)), .array(array)], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "filter callback").toBoolean {
                out.append(element)
            }
            return .array(JSArray(out))
        }
        case "forEach": return native("forEach") { [self] args, _ in
            let fn = args.first ?? .undefined
            for (index, element) in array.elements.enumerated() {
                _ = try await callValue(fn, [element, .number(Double(index)), .array(array)], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "forEach callback")
            }
            return .undefined
        }
        case "reduce": return native("reduce") { [self] args, _ in
            let fn = args.first ?? .undefined
            var accumulator: JSValue
            var startIndex = 0
            if args.count > 1 { accumulator = args[1] }
            else if let first = array.elements.first { accumulator = first; startIndex = 1 }
            else { throw JSThrow(value: JSInterpreter.jsError("TypeError: Reduce of empty array with no initial value")) }
            for index in startIndex..<array.elements.count {
                accumulator = try await callValue(fn, [accumulator, array.elements[index], .number(Double(index)), .array(array)], this: .undefined, describeCallee: "reduce callback")
            }
            return accumulator
        }
        case "find": return native("find") { [self] args, _ in
            let fn = args.first ?? .undefined
            for (index, element) in array.elements.enumerated() where try await callValue(fn, [element, .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "find callback").toBoolean {
                return element
            }
            return .undefined
        }
        case "findIndex": return native("findIndex") { [self] args, _ in
            let fn = args.first ?? .undefined
            for (index, element) in array.elements.enumerated() where try await callValue(fn, [element, .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "findIndex callback").toBoolean {
                return .number(Double(index))
            }
            return .number(-1)
        }
        case "reduceRight": return native("reduceRight") { [self] args, _ in
            let fn = args.first ?? .undefined
            var accumulator: JSValue
            var index = array.elements.count - 1
            if args.count > 1 { accumulator = args[1] }
            else if let last = array.elements.last { accumulator = last; index -= 1 }
            else { throw JSThrow(value: JSInterpreter.jsError("TypeError: Reduce of empty array with no initial value")) }
            while index >= 0 {
                accumulator = try await callValue(fn, [accumulator, array.elements[index], .number(Double(index)), .array(array)], this: .undefined, describeCallee: "reduceRight callback")
                index -= 1
            }
            return accumulator
        }
        case "findLast": return native("findLast") { [self] args, _ in
            let fn = args.first ?? .undefined
            for index in stride(from: array.elements.count - 1, through: 0, by: -1) where try await callValue(fn, [array.elements[index], .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "findLast callback").toBoolean {
                return array.elements[index]
            }
            return .undefined
        }
        case "findLastIndex": return native("findLastIndex") { [self] args, _ in
            let fn = args.first ?? .undefined
            for index in stride(from: array.elements.count - 1, through: 0, by: -1) where try await callValue(fn, [array.elements[index], .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "findLastIndex callback").toBoolean {
                return .number(Double(index))
            }
            return .number(-1)
        }
        case "some": return native("some") { [self] args, _ in
            let fn = args.first ?? .undefined
            for (index, element) in array.elements.enumerated() where try await callValue(fn, [element, .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "some callback").toBoolean {
                return .boolean(true)
            }
            return .boolean(false)
        }
        case "every": return native("every") { [self] args, _ in
            let fn = args.first ?? .undefined
            for (index, element) in array.elements.enumerated() where !(try await callValue(fn, [element, .number(Double(index))], this: (args.count > 1 ? args[1] : .undefined), describeCallee: "every callback").toBoolean) {
                return .boolean(false)
            }
            return .boolean(true)
        }
        case "sort": return native("sort") { [self] args, _ in
            if case .function = args.first {
                array.elements = try await mergeSort(array.elements, comparator: args[0])
            } else {
                array.elements.sort { $0.toJSString < $1.toJSString }
            }
            return .array(array)
        }
        case "toString": return native("toString") { _, _ in .string(array.elements.map { $0.isNullish ? "" : $0.toJSString }.joined(separator: ",")) }
        // Iteration protocol: return arrays (iterable via for-of / spread), matching
        // how the rest of the tier exposes iterators.
        case "keys": return native("keys") { _, _ in .array(JSArray(array.elements.indices.map { .number(Double($0)) })) }
        case "values": return native("values") { _, _ in .array(JSArray(array.elements)) }
        case "entries": return native("entries") { _, _ in
            .array(JSArray(array.elements.enumerated().map { .array(JSArray([.number(Double($0.offset)), $0.element])) }))
        }
        // ES2023 immutable variants: return a new array, leave the original alone.
        case "toReversed": return native("toReversed") { _, _ in .array(JSArray(array.elements.reversed())) }
        case "toSorted": return native("toSorted") { [self] args, _ in
            var copy = array.elements
            if case .function = args.first { copy = try await mergeSort(copy, comparator: args[0]) }
            else { copy.sort { $0.toJSString < $1.toJSString } }
            return .array(JSArray(copy))
        }
        case "with": return native("with") { args, _ in
            let raw = args.first?.toNumber ?? 0
            guard raw.isFinite, abs(raw) < Double(array.elements.count) + 1 else {
                throw JSThrow(value: JSInterpreter.jsError("RangeError: Invalid index"))
            }
            var index = Int(raw); if index < 0 { index += array.elements.count }
            guard array.elements.indices.contains(index) else {
                throw JSThrow(value: JSInterpreter.jsError("RangeError: Invalid index"))
            }
            var copy = array.elements
            copy[index] = args.count > 1 ? args[1] : .undefined
            return .array(JSArray(copy))
        }
        case "toSpliced": return native("toSpliced") { args, _ in
            var copy = array.elements
            let count = copy.count
            let rawStart = args.first?.toNumber ?? 0
            let clampedStart = rawStart.isFinite ? Swift.max(Double(-count - 1), Swift.min(rawStart, Double(count))) : 0
            var start = Int(clampedStart)
            if start < 0 { start = Swift.max(0, count + start) } else { start = Swift.min(start, count) }
            let deleteCount: Int
            if args.count > 1 {
                let raw = args[1].toNumber
                // Clamp to [0, count] as a Double before Int() (a huge negative or
                // positive raw would otherwise trap).
                let clamped = raw.isFinite ? Swift.max(0.0, Swift.min(raw, Double(count))) : 0.0
                deleteCount = Swift.min(Int(clamped), count - start)
            } else { deleteCount = count - start }
            let items = args.count > 2 ? Array(args[2...]) : []
            copy.replaceSubrange(start..<(start + deleteCount), with: items)
            return .array(JSArray(copy))
        }
        default:
            // Arrays can carry named properties (e.g. a match result's `.groups`).
            return array.properties[property] ?? .undefined
        }
    }

    /// Stable merge sort that awaits an async comparator (`sort((a,b) => …)`).
    private func mergeSort(_ elements: [JSValue], comparator: JSValue) async throws -> [JSValue] {
        guard elements.count > 1 else { return elements }
        let middle = elements.count / 2
        let left = try await mergeSort(Array(elements[..<middle]), comparator: comparator)
        let right = try await mergeSort(Array(elements[middle...]), comparator: comparator)
        var merged: [JSValue] = []
        var i = 0, j = 0
        while i < left.count && j < right.count {
            let order = try await callValue(comparator, [left[i], right[j]], this: .undefined, describeCallee: "sort comparator").toNumber
            if order <= 0 { merged.append(left[i]); i += 1 } else { merged.append(right[j]); j += 1 }
        }
        merged.append(contentsOf: left[i...])
        merged.append(contentsOf: right[j...])
        return merged
    }

    private func sliceBounds(count: Int, args: [JSValue]) -> (Int, Int) {
        var start = args.first.map { $0.toInt } ?? 0
        if start < 0 { start = Swift.max(0, count + start) }
        var end = args.count > 1 && !args[1].isNullish ? args[1].toInt : count
        if end < 0 { end = Swift.max(0, count + end) }
        start = Swift.min(Swift.max(0, start), count)
        end = Swift.min(Swift.max(start, end), count)
        return (start, end)
    }

    // MARK: String methods

    func stringMember(_ string: String, _ property: String) -> JSValue {
        switch property {
        case "length": return .number(Double(string.utf16.count))
        case "toUpperCase": return native { _, _ in .string(string.uppercased()) }
        case "toLowerCase": return native { _, _ in .string(string.lowercased()) }
        case "trim": return native { _, _ in .string(string.trimmingCharacters(in: .whitespacesAndNewlines)) }
        case "trimStart": return native { _, _ in .string(String(string.drop { $0.isWhitespace })) }
        case "trimEnd": return native { _, _ in .string(String(string.reversed().drop { $0.isWhitespace }.reversed())) }
        case "toString", "valueOf": return native { _, _ in .string(string) }
        case "charAt": return native { args, _ in
            let chars = Array(string); let i = (args.first?.toInt ?? 0)
            return .string(chars.indices.contains(i) ? String(chars[i]) : "")
        }
        case "at": return native { args, _ in
            let chars = Array(string)
            let raw = args.first?.toNumber ?? 0
            // Out of |count| is out of bounds anyway; guard the magnitude so a huge
            // finite index can't trap in Int().
            guard raw.isFinite, abs(raw) <= Double(chars.count) else { return .undefined }
            var i = Int(raw)
            if i < 0 { i += chars.count } // str.at(-1) is the last character
            return chars.indices.contains(i) ? .string(String(chars[i])) : .undefined
        }
        case "charCodeAt": return native { args, _ in
            let units = Array(string.utf16); let i = (args.first?.toInt ?? 0)
            return units.indices.contains(i) ? .number(Double(units[i])) : .number(.nan)
        }
        case "codePointAt": return native { args, _ in
            let scalars = Array(string.unicodeScalars); let i = (args.first?.toInt ?? 0)
            return scalars.indices.contains(i) ? .number(Double(scalars[i].value)) : .undefined
        }
        case "indexOf": return native { args, _ in
            let needle = args.first?.toJSString ?? "undefined"
            // Optional fromIndex — search starting at that character (clamp-safe).
            let from = args.count > 1 ? Self.clampIndex(args[1].toNumber, Array(string).count) : 0
            let searchStart = string.index(string.startIndex, offsetBy: Swift.min(from, string.count))
            if let range = string.range(of: needle, range: searchStart..<string.endIndex) {
                return .number(Double(string.distance(from: string.startIndex, to: range.lowerBound)))
            }
            return .number(-1)
        }
        case "lastIndexOf": return native { args, _ in
            let needle = args.first?.toJSString ?? "undefined"
            if let range = string.range(of: needle, options: .backwards) {
                return .number(Double(string.distance(from: string.startIndex, to: range.lowerBound)))
            }
            return .number(-1)
        }
        case "includes": return native { args, _ in .boolean(string.contains(args.first?.toJSString ?? "")) }
        case "startsWith": return native { args, _ in
            let search = args.first?.toJSString ?? ""
            let chars = Array(string)
            // Optional start position, clamped to [0, count] before Int() (no trap).
            let pos = args.count > 1 ? Self.clampIndex(args[1].toNumber, chars.count) : 0
            return .boolean(String(chars[pos...]).hasPrefix(search))
        }
        case "endsWith": return native { args, _ in
            let search = args.first?.toJSString ?? ""
            let chars = Array(string)
            // Optional end position (the string is treated as if this long).
            let end = args.count > 1 ? Self.clampIndex(args[1].toNumber, chars.count) : chars.count
            return .boolean(String(chars[..<end]).hasSuffix(search))
        }
        case "slice", "substring": return native { [self] args, _ in
            let chars = Array(string); let count = chars.count
            if property == "substring" {
                var a = Swift.min(Swift.max(0, (args.first?.toInt ?? 0)), count)
                var b = args.count > 1 ? Swift.min(Swift.max(0, args[1].toInt), count) : count
                if a > b { swap(&a, &b) }
                return .string(String(chars[a..<b]))
            }
            let (a, b) = sliceBounds(count: count, args: args)
            return .string(String(chars[a..<b]))
        }
        case "substr": return native { args, _ in
            let chars = Array(string); let count = chars.count
            var start = (args.first?.toInt ?? 0); if start < 0 { start = Swift.max(0, count + start) }
            start = Swift.min(start, count)
            let length = args.count > 1 ? Swift.max(0, args[1].toInt) : count - start
            let end = Swift.min(count, start + length)
            return .string(String(chars[start..<end]))
        }
        case "padStart", "padEnd": return native { args, _ in
            // Clamp the target: non-finite would trap in Int(), huge would OOM.
            let rawTarget = args.first?.toNumber ?? 0
            let target = rawTarget.isFinite ? Int(Swift.max(0, Swift.min(rawTarget, Double(Self.maxAllocation)))) : 0
            let current = string.count
            guard target > current else { return .string(string) }
            let pad = args.count > 1 ? args[1].toJSString : " "
            guard !pad.isEmpty else { return .string(string) }
            // Build the fill in O(n), not by repeated prepend (which is O(n²)).
            let needed = target - current
            let fill = String(String(repeating: pad, count: needed / pad.count + 1).prefix(needed))
            return .string(property == "padStart" ? fill + string : string + fill)
        }
        case "repeat": return native { args, _ in
            // Guard the allocation: a huge/negative/non-finite count would OOM, and
            // Int(non-finite) traps outright. Match JS's RangeError, fail loud.
            let n = args.first?.toNumber ?? 0
            guard n.isFinite, n >= 0 else { throw JSThrow(value: JSInterpreter.jsError("RangeError: Invalid count value")) }
            guard n <= Double(Self.maxAllocation), string.utf8.count &* Int(n) <= Self.maxAllocation else {
                throw JSThrow(value: JSInterpreter.jsError("RangeError: Invalid string length"))
            }
            return .string(String(repeating: string, count: Int(n)))
        }
        case "split": return native { [self] args, _ in splitString(string, args) }
        case "replace", "replaceAll": return native { [self] args, _ in
            try await replaceString(string, args, all: property == "replaceAll")
        }
        case "match": return native { [self] args, _ in matchString(string, args) }
        case "matchAll": return native { args, _ in
            guard case let .regex(re, _)? = args.first else { return .array(JSArray()) }
            let ns = string as NSString
            let matches = re.matches(in: string, range: NSRange(location: 0, length: ns.length)).map { match -> JSValue in
                let groups = (0..<match.numberOfRanges).map { index -> JSValue in
                    let range = match.range(at: index)
                    return range.location == NSNotFound ? .undefined : .string(ns.substring(with: range))
                }
                let result = JSArray(groups)  // [full, ...captureGroups]
                result.properties["groups"] = Self.namedGroups(match, ns, re.pattern)
                return .array(result)
            }
            return .array(JSArray(matches))  // an array is for-of / spread iterable, like the real iterator
        }
        case "search": return native { args, _ in
            guard case let .regex(re, _)? = args.first else {
                return .number(Double((string as NSString).range(of: args.first?.toJSString ?? "").location == NSNotFound ? -1 : (string as NSString).range(of: args.first?.toJSString ?? "").location))
            }
            let ns = string as NSString
            let match = re.firstMatch(in: string, range: NSRange(location: 0, length: ns.length))
            return .number(Double(match?.range.location ?? -1))
        }
        case "test": return native { _, _ in .boolean(false) } // strings don't have test; guard
        case "concat": return native { args, _ in .string(string + args.map { $0.toJSString }.joined()) }
        case "normalize": return native { _, _ in .string(string) }
        case "localeCompare": return native { args, _ in
            switch string.compare(args.first?.toJSString ?? "") {
            case .orderedAscending: return .number(-1)
            case .orderedDescending: return .number(1)
            case .orderedSame: return .number(0)
            }
        }
        default:
            return .undefined
        }
    }

    private func splitString(_ string: String, _ args: [JSValue]) -> JSValue {
        guard let first = args.first else { return .array(JSArray([.string(string)])) }
        // Optional limit: `str.split(sep, n)` keeps at most n parts.
        let limit: Int? = (args.count > 1 && args[1].toNumber.isFinite) ? Swift.max(0, args[1].toInt) : nil
        func result(_ parts: [String]) -> JSValue {
            let capped = limit.map { Array(parts.prefix($0)) } ?? parts
            return .array(JSArray(capped.map { .string($0) }))
        }
        if case let .regex(re, _) = first {
            let ns = string as NSString
            var parts: [String] = []
            var start = 0
            for match in re.matches(in: string, range: NSRange(location: 0, length: ns.length)) where match.range.length > 0 {
                parts.append(ns.substring(with: NSRange(location: start, length: match.range.location - start)))
                start = match.range.location + match.range.length
            }
            parts.append(ns.substring(from: start))
            return result(parts)
        }
        let separator = first.toJSString
        return result(separator.isEmpty ? string.map { String($0) } : string.components(separatedBy: separator))
    }

    private func replaceString(_ string: String, _ args: [JSValue], all: Bool) async throws -> JSValue {
        guard args.count >= 2 else { return .string(string) }
        // Function replacer: `str.replace(re, (m, g1, …, offset, whole) => …)`.
        if case let .function(fn) = args[1] {
            return .string(try await replaceUsingFunction(string, args[0], fn, all: all))
        }
        if case let .regex(re, flags) = args[0] {
            let global = all || flags.contains("g")
            let ns = string as NSString
            let template = args[1].toJSString
            // Substitute with JS replacement semantics ($&, $$, $`, $', $n), which
            // differ from NSRegularExpression's template ($0, escaping via `\`). We
            // stitch by hand rather than hand the JS string to NSRegex as a template.
            let allMatches = re.matches(in: string, range: NSRange(location: 0, length: ns.length))
            let matches = global ? allMatches : Array(allMatches.prefix(1))
            if matches.isEmpty { return .string(string) }
            var result = ""
            var cursor = 0
            for match in matches {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                result += Self.expandReplacement(template, match, ns)
                cursor = match.range.location + match.range.length
            }
            result += ns.substring(from: cursor)
            return .string(result)
        }
        // String needle: JS still expands $&/$$/$`/$' in the replacement (no groups).
        let needle = args[0].toJSString
        let template = args[1].toJSString
        let ns = string as NSString
        func replaceOnce(from start: Int) -> Int? {
            let searchRange = NSRange(location: start, length: ns.length - start)
            let found = ns.range(of: needle, options: [], range: searchRange)
            return found.location == NSNotFound ? nil : found.location
        }
        guard needle.isEmpty == false else { return .string(string) }
        var result = ""
        var cursor = 0
        while let at = replaceOnce(from: cursor) {
            result += ns.substring(with: NSRange(location: cursor, length: at - cursor))
            result += Self.expandStringReplacement(template, matchRange: NSRange(location: at, length: (needle as NSString).length), ns)
            cursor = at + (needle as NSString).length
            if !all { break }
        }
        result += ns.substring(from: cursor)
        return .string(result)
    }

    /// Expands a JS regex-`replace` replacement string against one match:
    /// `$$`→`$`, `$&`→whole match, `` $` ``→text before, `$'`→text after, `$n`/`$nn`→
    /// capture group n (else left literal). A bare `\` stays literal, as in JS.
    static func expandReplacement(_ template: String, _ match: NSTextCheckingResult, _ ns: NSString) -> String {
        let chars = Array(template)
        let whole = match.range
        var out = ""
        var i = 0
        while i < chars.count {
            guard chars[i] == "$", i + 1 < chars.count else { out.append(chars[i]); i += 1; continue }
            let next = chars[i + 1]
            switch next {
            case "$": out.append("$"); i += 2
            case "&": out += ns.substring(with: whole); i += 2
            case "`": out += ns.substring(to: whole.location); i += 2
            case "'": out += ns.substring(from: whole.location + whole.length); i += 2
            default:
                if next.isNumber, let (group, consumed) = Self.captureRef(chars, i + 1, match.numberOfRanges) {
                    let range = match.range(at: group)
                    if range.location != NSNotFound { out += ns.substring(with: range) }
                    i += 1 + consumed
                } else {
                    out.append("$"); i += 1
                }
            }
        }
        return out
    }

    /// Like `expandReplacement` but for a string-needle match: no capture groups.
    static func expandStringReplacement(_ template: String, matchRange whole: NSRange, _ ns: NSString) -> String {
        let chars = Array(template)
        var out = ""
        var i = 0
        while i < chars.count {
            guard chars[i] == "$", i + 1 < chars.count else { out.append(chars[i]); i += 1; continue }
            switch chars[i + 1] {
            case "$": out.append("$"); i += 2
            case "&": out += ns.substring(with: whole); i += 2
            case "`": out += ns.substring(to: whole.location); i += 2
            case "'": out += ns.substring(from: whole.location + whole.length); i += 2
            default: out.append("$"); i += 1
            }
        }
        return out
    }

    /// Reads a `$n` / `$nn` capture reference starting at `start`, preferring the
    /// two-digit form when it names a real group. Returns (group, digitsConsumed).
    private static func captureRef(_ chars: [Character], _ start: Int, _ groupCount: Int) -> (Int, Int)? {
        guard start < chars.count, chars[start].isNumber else { return nil }
        if start + 1 < chars.count, chars[start + 1].isNumber,
           let two = Int(String(chars[start]) + String(chars[start + 1])), two >= 1, two < groupCount {
            return (two, 2)
        }
        if let one = Int(String(chars[start])), one >= 1, one < groupCount { return (one, 1) }
        return nil
    }

    /// `str.replace(pattern, fn)` where `fn` is called per match with
    /// `(match, ...captureGroups, offset, whole)` and its result substituted.
    private func replaceUsingFunction(_ string: String, _ pattern: JSValue, _ fn: JSFunction, all: Bool) async throws -> String {
        let ns = string as NSString
        if case let .regex(re, flags) = pattern {
            let global = all || flags.contains("g")
            let allMatches = re.matches(in: string, range: NSRange(location: 0, length: ns.length))
            let matches = global ? allMatches : Array(allMatches.prefix(1))
            var result = ""
            var cursor = 0
            for match in matches {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                var callArgs: [JSValue] = (0..<match.numberOfRanges).map { index in
                    let range = match.range(at: index)
                    return range.location == NSNotFound ? .undefined : .string(ns.substring(with: range))
                }
                callArgs.append(.number(Double(match.range.location)))
                callArgs.append(.string(string))
                result += (try await fn.call(callArgs, .undefined)).toJSString
                cursor = match.range.location + match.range.length
            }
            result += ns.substring(from: cursor)
            return result
        }
        // String needle: replace the first (or every, for replaceAll) occurrence.
        let needle = pattern.toJSString
        guard !needle.isEmpty else { return string }
        var result = ""
        var remainder = Substring(string)
        var offset = 0
        while let range = remainder.range(of: needle) {
            result += remainder[remainder.startIndex..<range.lowerBound]
            let matchOffset = offset + remainder.distance(from: remainder.startIndex, to: range.lowerBound)
            result += (try await fn.call([.string(needle), .number(Double(matchOffset)), .string(string)], .undefined)).toJSString
            offset = matchOffset + needle.count
            remainder = remainder[range.upperBound...]
            if !all { break }
        }
        result += remainder
        return result
    }

    private func matchString(_ string: String, _ args: [JSValue]) -> JSValue {
        guard case let .regex(re, flags) = args.first else { return .null }
        let ns = string as NSString
        let matches = re.matches(in: string, range: NSRange(location: 0, length: ns.length))
        guard let first = matches.first else { return .null }
        if flags.contains("g") { return .array(JSArray(matches.map { .string(ns.substring(with: $0.range)) })) }
        let result = JSArray((0..<first.numberOfRanges).map { index in
            let range = first.range(at: index)
            return range.location == NSNotFound ? .undefined : .string(ns.substring(with: range))
        })
        // A non-global match carries `index` (match position, UTF-16 units like JS),
        // `input`, and `groups`. Scanners rely on `.index` (Mustache's tokenizer does).
        result.properties["index"] = .number(Double(first.range.location))
        result.properties["input"] = .string(string)
        result.properties["groups"] = Self.namedGroups(first, ns, re.pattern)
        return .array(result)
    }

    /// Builds a match result's `groups` object from `(?<name>…)` captures, or
    /// `undefined` when the pattern has none (matching JS).
    static func namedGroups(_ match: NSTextCheckingResult, _ ns: NSString, _ pattern: String) -> JSValue {
        let names = captureGroupNames(pattern)
        guard !names.isEmpty else { return .undefined }
        let object = JSObject()
        for name in names {
            let range = match.range(withName: name)
            object.properties[name] = range.location == NSNotFound ? .undefined : .string(ns.substring(with: range))
        }
        return .object(object)
    }

    /// Clamps a (possibly huge/non-finite) numeric index to `[0, count]` and
    /// returns it as an Int — safe against the Int(Double) overflow trap.
    static func clampIndex(_ raw: Double, _ count: Int) -> Int {
        guard raw.isFinite else { return 0 }
        return Int(Swift.max(0.0, Swift.min(raw, Double(count))))
    }

    /// Like `clampIndex`, but a negative index counts from the end (fill/slice/etc.).
    static func clampIndex(negativeAware raw: Double, _ count: Int) -> Int {
        guard raw.isFinite else { return 0 }
        var i = Int(Swift.max(Double(-count), Swift.min(raw, Double(count))))
        if i < 0 { i += count }
        return Swift.max(0, Swift.min(i, count))
    }

    /// Ordered `(?<name>…)` group names in a pattern. The `[A-Za-z_]` after `<`
    /// excludes lookbehind `(?<=` / `(?<!`.
    static func captureGroupNames(_ pattern: String) -> [String] {
        guard let finder = try? NSRegularExpression(pattern: "\\(\\?<([A-Za-z_][A-Za-z0-9_]*)>") else { return [] }
        let ns = pattern as NSString
        return finder.matches(in: pattern, range: NSRange(location: 0, length: ns.length)).compactMap {
            let range = $0.range(at: 1)
            return range.location == NSNotFound ? nil : ns.substring(with: range)
        }
    }

    // MARK: Number / boolean / date / regex / function members

    func numberMember(_ value: Double, _ property: String) -> JSValue {
        // Digit/radix counts are clamped and finiteness-checked; Int(non-finite) traps.
        func count(_ args: [JSValue], default def: Int, min lo: Int, max hi: Int) -> Int {
            guard let raw = args.first?.toNumber, raw.isFinite else { return def }
            return Swift.min(hi, Swift.max(lo, Int(raw)))
        }
        switch property {
        case "toFixed": return native { args, _ in .string(String(format: "%.\(count(args, default: 0, min: 0, max: 100))f", value)) }
        case "toString": return native { args, _ in
            if let raw = args.first?.toNumber, raw.isFinite {
                let radix = Int(raw)
                if radix != 10, radix >= 2, radix <= 36, value == value.rounded(), value.magnitude < 9e18 {
                    return .string(String(Int(value), radix: radix))
                }
            }
            return .string(JSValue.numberToString(value))
        }
        case "toPrecision": return native { args, _ in
            guard let raw = args.first?.toNumber, raw.isFinite else { return .string(JSValue.numberToString(value)) }
            return .string(String(format: "%.\(Swift.min(100, Swift.max(1, Int(raw))))g", value))
        }
        case "toExponential": return native { args, _ in
            // Clamp to [0, 100] as a Double before Int() so a huge finite digit
            // count can't trap.
            let digits = (args.first?.toNumber).flatMap { $0.isFinite ? Int(Swift.max(0.0, Swift.min($0, 100.0))) : nil }
            // JS uses a lowercase `e` with a signed exponent; %e matches that.
            let formatted = digits.map { String(format: "%.\($0)e", value) } ?? String(format: "%e", value)
            return .string(formatted)
        }
        case "toLocaleString": return native { args, _ in
            let formatter = NumberFormatter()
            if case let .string(locale)? = args.first { formatter.locale = Locale(identifier: locale) }
            else { formatter.locale = Locale(identifier: "en-US") }
            formatter.numberStyle = .decimal
            formatter.maximumFractionDigits = 3
            // Second arg options: currency / percent styles and fraction-digit counts.
            if args.count > 1, case let .object(options) = args[1] {
                switch (try? options.get("style"))?.toJSString {
                case "currency":
                    formatter.numberStyle = .currency
                    if let code = (try? options.get("currency"))?.toJSString, !code.isEmpty { formatter.currencyCode = code }
                case "percent":
                    formatter.numberStyle = .percent
                default:
                    break
                }
                if let min = (try? options.get("minimumFractionDigits"))?.toNumber, min.isFinite {
                    formatter.minimumFractionDigits = Int(Swift.max(0.0, Swift.min(min, 20.0)))
                }
                if let max = (try? options.get("maximumFractionDigits"))?.toNumber, max.isFinite {
                    formatter.maximumFractionDigits = Int(Swift.max(0.0, Swift.min(max, 20.0)))
                }
            }
            return .string(formatter.string(from: NSNumber(value: value)) ?? JSValue.numberToString(value))
        }
        case "valueOf": return native { _, _ in .number(value) }
        default: return .undefined
        }
    }

    func booleanMember(_ value: Bool, _ property: String) -> JSValue {
        switch property {
        case "toString": return native { _, _ in .string(value ? "true" : "false") }
        case "valueOf": return native { _, _ in .boolean(value) }
        default: return .undefined
        }
    }

    func dateMember(_ ms: Double, _ property: String) -> JSValue {
        let date = Date(timeIntervalSince1970: ms / 1000)
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let components = utc.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        // We compute in UTC, so the getUTC* variants share the local getters here.
        switch property {
        case "getTime", "valueOf": return native { _, _ in .number(ms) }
        case "getFullYear", "getUTCFullYear": return native { _, _ in .number(Double(components.year ?? 0)) }
        case "getMonth", "getUTCMonth": return native { _, _ in .number(Double((components.month ?? 1) - 1)) }
        case "getDate", "getUTCDate": return native { _, _ in .number(Double(components.day ?? 0)) }
        case "getDay", "getUTCDay": return native { _, _ in .number(Double((components.weekday ?? 1) - 1)) }
        case "getHours", "getUTCHours": return native { _, _ in .number(Double(components.hour ?? 0)) }
        case "getMinutes", "getUTCMinutes": return native { _, _ in .number(Double(components.minute ?? 0)) }
        case "getSeconds", "getUTCSeconds": return native { _, _ in .number(Double(components.second ?? 0)) }
        case "getMilliseconds", "getUTCMilliseconds": return native { _, _ in .number(Double(((Int((ms.isFinite ? ms : 0).rounded(.towardZero)) % 1000) + 1000) % 1000)) }
        case "getTimezoneOffset": return native { _, _ in .number(0) }
        case "toISOString", "toJSON": return native { _, _ in .string(JSValue.isoString(ms)) }
        case "toString", "toLocaleDateString", "toLocaleString", "toDateString",
             "toUTCString", "toGMTString", "toTimeString", "toLocaleTimeString":
            return native { _, _ in .string(JSValue.isoString(ms)) }
        default: return .undefined
        }
    }

    func regexMember(_ re: NSRegularExpression, _ flags: String, _ property: String) -> JSValue {
        let stateful = flags.contains("g") || flags.contains("y")  // g/y track lastIndex
        // Finds the next match honoring lastIndex for g/y, and advances it; returns
        // nil (and resets lastIndex) at the end, so a scan loop terminates.
        func nextMatch(_ subject: String) -> NSTextCheckingResult? {
            let ns = subject as NSString
            let start = stateful ? Swift.min(regexLastIndex[ObjectIdentifier(re)] ?? 0, ns.length) : 0
            guard let match = re.firstMatch(in: subject, range: NSRange(location: start, length: ns.length - start)) else {
                if stateful { regexLastIndex[ObjectIdentifier(re)] = 0 }
                return nil
            }
            if stateful { regexLastIndex[ObjectIdentifier(re)] = match.range.location + Swift.max(1, match.range.length) }
            return match
        }
        switch property {
        case "test": return native("test") { [self] args, _ in
            .boolean(nextMatch(args.first?.toJSString ?? "") != nil)
        }
        case "exec": return native("exec") { [self] args, _ in
            let subject = args.first?.toJSString ?? ""
            let ns = subject as NSString
            guard let match = nextMatch(subject) else { return .null }
            let result = JSArray((0..<match.numberOfRanges).map { index in
                let range = match.range(at: index)
                return range.location == NSNotFound ? .undefined : .string(ns.substring(with: range))
            })
            result.properties["groups"] = Self.namedGroups(match, ns, re.pattern)
            return .array(result)
        }
        case "lastIndex": return .number(Double(regexLastIndex[ObjectIdentifier(re)] ?? 0))
        case "source": return .string(re.pattern)
        case "flags": return .string(flags)
        case "global": return .boolean(flags.contains("g"))
        case "sticky": return .boolean(flags.contains("y"))
        case "ignoreCase": return .boolean(flags.contains("i"))
        case "multiline": return .boolean(flags.contains("m"))
        default: return .undefined
        }
    }

    func functionMember(_ fn: JSFunction, _ property: String) -> JSValue {
        switch property {
        case "name": return .string(fn.name)
        case "call": return native("call") { [self] args, _ in
            let this = args.first ?? .undefined
            return try await callValue(.function(fn), Array(args.dropFirst()), this: this, describeCallee: fn.name)
        }
        case "apply": return native("apply") { [self] args, _ in
            let this = args.first ?? .undefined
            var callArgs: [JSValue] = []
            if args.count > 1, case let .array(array) = args[1] { callArgs = array.elements }
            return try await callValue(.function(fn), callArgs, this: this, describeCallee: fn.name)
        }
        case "bind": return native("bind") { [self] args, _ in
            let boundThis = args.first ?? .undefined
            let bound = Array(args.dropFirst())
            return native(fn.name) { innerArgs, _ in
                try await self.callValue(.function(fn), bound + innerArgs, this: boundThis, describeCallee: fn.name)
            }
        }
        default:
            return fn.properties[property] ?? .undefined
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Operators.swift
//  BrowserKit — JSDOM tier
//
//  Binary, unary, equality, and comparison operators with JavaScript coercion.
//

import Foundation
import JSToSwiftKit

extension JSInterpreter {
    // MARK: Binary

    func applyBinary(_ op: String, _ left: Expression, _ right: Expression, _ scope: Scope) async throws -> JSValue {
        let l = try await eval(left, scope)
        switch op {
        case "&&": return l.toBoolean ? try await eval(right, scope) : l
        case "||": return l.toBoolean ? l : try await eval(right, scope)
        case "??": return l.isNullish ? try await eval(right, scope) : l
        default: return try applyBinaryValues(op, l, try await eval(right, scope))
        }
    }

    /// Combines two already-evaluated operands (also used by compound assignment).
    func applyBinaryValues(_ op: String, _ l: JSValue, _ r: JSValue) throws -> JSValue {
        switch op {
        case "+":
            if isStringish(l) || isStringish(r) { return .string(l.toJSString + r.toJSString) }
            return .number(l.toNumber + r.toNumber)
        case "-": return .number(l.toNumber - r.toNumber)
        case "*": return .number(l.toNumber * r.toNumber)
        case "/": return .number(l.toNumber / r.toNumber)
        case "%": return .number(l.toNumber.truncatingRemainder(dividingBy: r.toNumber))
        case "**": return .number(pow(l.toNumber, r.toNumber))
        case "&": return .number(Double(toInt32(l) & toInt32(r)))
        case "|": return .number(Double(toInt32(l) | toInt32(r)))
        case "^": return .number(Double(toInt32(l) ^ toInt32(r)))
        case "<<": return .number(Double(toInt32(l) << (toUInt32(r) & 31)))
        case ">>": return .number(Double(toInt32(l) >> (toUInt32(r) & 31)))
        case ">>>": return .number(Double(toUInt32(l) >> (toUInt32(r) & 31)))
        case "<": return .boolean(compare(l, r) == .lessThan)
        case "<=": let c = compare(l, r); return .boolean(c == .lessThan || c == .equal)
        case ">": return .boolean(compare(l, r) == .greaterThan)
        case ">=": let c = compare(l, r); return .boolean(c == .greaterThan || c == .equal)
        case "==": return .boolean(looseEquals(l, r))
        case "!=": return .boolean(!looseEquals(l, r))
        case "===": return .boolean(strictEquals(l, r))
        case "!==": return .boolean(!strictEquals(l, r))
        case "instanceof": return .boolean(try isInstance(l, of: r))
        case "in": return .boolean(propertyExists(l.toJSString, in: r))
        default: throw JSThrow(value: JSInterpreter.jsError("SyntaxError: unsupported operator \(op)"))
        }
    }

    /// `l instanceof r`: r must be a constructor. Recognizes the built-in
    /// constructors by name (Object/Array/Function/Error family/Date/RegExp) and
    /// otherwise walks `l`'s prototype chain for `r.prototype`.
    private func isInstance(_ l: JSValue, of r: JSValue) throws -> Bool {
        guard case let .function(constructor) = r else {
            throw JSThrow(value: JSInterpreter.jsError("TypeError: Right-hand side of 'instanceof' is not callable"))
        }
        switch constructor.name {
        case "Object": if case .object = l { return true }; if case .array = l { return true }; if case .function = l { return true }; if case .date = l { return true }; if case .regex = l { return true }; return false
        case "Array": if case .array = l { return true }; return false
        case "Function": if case .function = l { return true }; return false
        case "Date": if case .date = l { return true }; return false
        case "RegExp": if case .regex = l { return true }; return false
        case "Error":
            guard case let .object(o) = l else { return false }
            if Self.errorClasses.contains(o.className) { return true }
            // A custom subclass (class X extends Error): Error.prototype is in its chain.
            if case let .object(errorProto)? = constructor.properties["prototype"] {
                var proto = o.prototype
                while let candidate = proto { if candidate === errorProto { return true }; proto = candidate.prototype }
            }
            return false
        case "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError":
            if case let .object(o) = l { return o.className == constructor.name }; return false
        default:
            guard case let .object(instance) = l, case let .object(prototype)? = constructor.properties["prototype"] else { return false }
            var proto = instance.prototype
            while let candidate = proto { if candidate === prototype { return true }; proto = candidate.prototype }
            return false
        }
    }

    private static let errorClasses: Set<String> = ["Error", "TypeError", "RangeError", "SyntaxError", "ReferenceError", "EvalError"]

    /// `key in value`: own-or-inherited property on an object, or a valid index /
    /// `length` on an array. (Also used by `Reflect.has`.)
    func propertyExists(_ key: String, in value: JSValue) -> Bool {
        switch value {
        case let .object(object):
            if object.hasOwn(key) || object.findAccessor(key) != nil { return true }
            var proto = object.prototype
            while let candidate = proto { if candidate.hasOwn(key) { return true }; proto = candidate.prototype }
            return false
        case let .array(array):
            if key == "length" { return true }
            if let index = Int(key) { return index >= 0 && index < array.elements.count }
            return false
        default:
            return false
        }
    }

    // MARK: Unary

    func applyUnary(_ op: String, _ operand: Expression, _ scope: Scope) async throws -> JSValue {
        if op == "typeof" {
            // `typeof undeclared` is "undefined" rather than a ReferenceError — but a
            // name that resolves via the global object (a UMD export, `window.X`) has
            // its real type, so `typeof SomeGlobal !== 'undefined'` guards work.
            if case let .identifier(name) = operand, scope.lookup(name) == nil, !globalObject.hasOwn(name) {
                return .string("undefined")
            }
            return .string(try await eval(operand, scope).typeOf)
        }
        if op == "delete" {
            switch operand {
            case let .member(object, property):
                if case let .object(o) = try await eval(object, scope) { o.deleteOwn(property) }
                return .boolean(true)
            case let .index(object, index):
                let base = try await eval(object, scope)
                let key = try await eval(index, scope)
                if case let .object(o) = base { o.deleteOwn(key.toJSString) }
                return .boolean(true)
            default:
                return .boolean(true)
            }
        }
        let value = try await eval(operand, scope)
        switch op {
        case "!": return .boolean(!value.toBoolean)
        case "-": return .number(-value.toNumber)
        case "+": return .number(value.toNumber)
        case "~": return .number(Double(~toInt32(value)))
        case "void": return .undefined
        default: throw JSThrow(value: JSInterpreter.jsError("SyntaxError: unsupported unary operator \(op)"))
        }
    }

    // MARK: Equality / comparison

    func strictEquals(_ l: JSValue, _ r: JSValue) -> Bool {
        switch (l, r) {
        case (.undefined, .undefined), (.null, .null): return true
        case let (.boolean(a), .boolean(b)): return a == b
        case let (.number(a), .number(b)): return a == b       // NaN != NaN, +0 == -0 by IEEE
        case let (.string(a), .string(b)): return a == b
        case let (.date(a), .date(b)): return a == b
        default: return l.sameReference(as: r)
        }
    }

    func looseEquals(_ l: JSValue, _ r: JSValue) -> Bool {
        // null and undefined equal only each other.
        if l.isNullish || r.isNullish { return l.isNullish && r.isNullish }
        if strictEquals(l, r) { return true }
        // No object-to-primitive coercion here (rare in bootstrap scripts).
        if isObjectish(l) || isObjectish(r) { return false }
        // Mixed primitives compare by number: 1 == "1", true == 1, "" == 0.
        return l.toNumber == r.toNumber
    }

    func compare(_ l: JSValue, _ r: JSValue) -> JSOrdering {
        if case let .string(a) = l, case let .string(b) = r {
            return a == b ? .equal : (a < b ? .lessThan : .greaterThan)
        }
        let a = l.toNumber, b = r.toNumber
        if a.isNaN || b.isNaN { return .unordered }
        return a == b ? .equal : (a < b ? .lessThan : .greaterThan)
    }

    // MARK: Coercion helpers

    /// Whether `value` makes `+` concatenate: its ToPrimitive (default hint) is a
    /// string. Strings, dates, and — since this tier has no numeric `valueOf` on
    /// them — arrays and objects (`[1,2] + [3,4]` is "1,23,4"; `[] + 5` is "5").
    private func isStringish(_ value: JSValue) -> Bool {
        switch value {
        case .string, .date, .array, .object: return true
        default: return false
        }
    }

    func isObjectish(_ value: JSValue) -> Bool {
        switch value {
        case .object, .array, .function, .regex: return true
        default: return false
        }
    }

    func toInt32(_ value: JSValue) -> Int32 {
        let n = value.toNumber
        guard n.isFinite else { return 0 }
        let truncated = n.rounded(.towardZero)
        let mod = truncated.truncatingRemainder(dividingBy: 4294967296.0)
        var int = Int64(mod)
        if int < 0 { int += 4294967296 }
        if int >= 2147483648 { int -= 4294967296 }
        return Int32(int)
    }

    func toUInt32(_ value: JSValue) -> UInt32 { UInt32(bitPattern: toInt32(value)) }
}

/// A four-way comparison result: JS relational operators are all false when an
/// operand is NaN, which the `unordered` case represents.
enum JSOrdering {
    case lessThan, equal, greaterThan, unordered
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// A recovered Swift type. The spec's rule is to expose the *strongest* valid
/// Swift type at public boundaries and fall back to `JSValue` only when nothing
/// stronger is provable.
public indirect enum SwiftType: Equatable {
    case double
    case string
    case bool
    case void
    case int
    case array(SwiftType)
    case dictionary(SwiftType, SwiftType)
    case optional(SwiftType)
    case jsValue
    case named(String)

    public var swiftName: String {
        switch self {
        case .double: return "Double"
        case .string: return "String"
        case .bool: return "Bool"
        case .void: return "Void"
        case .int: return "Int"
        case let .array(element): return "[\(element.swiftName)]"
        case let .dictionary(key, value): return "[\(key.swiftName): \(value.swiftName)]"
        case let .optional(wrapped): return "\(wrapped.swiftName)?"
        case .jsValue: return "JSValue"
        case let .named(name): return name
        }
    }

    public var isDynamic: Bool {
        switch self {
        case .jsValue: return true
        case let .array(element): return element.isDynamic
        case let .dictionary(key, value): return key.isDynamic || value.isDynamic
        case let .optional(wrapped): return wrapped.isDynamic
        default: return false
        }
    }
}

/// Maps a TypeScript type reference to the strongest Swift type. `number` becomes
/// `Double` (JS numbers are IEEE-754 doubles); `any`/`unknown`/missing degrade to
/// the dynamic `JSValue` fallback rather than a wrong static type.
public enum TypeMapper {
    public static func map(_ ref: TypeRef?, optional: Bool = false) -> SwiftType {
        let base = mapBase(ref)
        return optional ? .optional(base) : base
    }

    private static func mapBase(_ ref: TypeRef?) -> SwiftType {
        guard let ref else { return .jsValue }
        switch ref {
        case let .named(name):
            switch name {
            case "number": return .double
            case "string": return .string
            case "boolean": return .bool
            case "void": return .void
            case "any", "unknown", "undefined", "null": return .jsValue
            default: return .named(name)
            }
        case let .array(element):
            return .array(mapBase(element))
        case let .generic(name, arguments):
            switch name {
            case "Array", "ReadonlyArray":
                return arguments.first.map { .array(mapBase($0)) } ?? .jsValue
            case "Promise":
                // A property/return of Promise<T> carries T; async-ness is applied
                // where the method signature is recovered.
                return arguments.first.map { mapBase($0) } ?? .void
            case "Record", "Map":
                guard arguments.count == 2 else { return .jsValue }
                return .dictionary(mapBase(arguments[0]), mapBase(arguments[1]))
            case "Set":
                return arguments.first.map { .named("Set<\(mapBase($0).swiftName)>") } ?? .jsValue
            default:
                return .jsValue
            }
        }
    }
}

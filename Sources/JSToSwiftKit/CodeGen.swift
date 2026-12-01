// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// A recovered public Swift signature — the API-recovery stage's output, kept
/// separate from body lowering so the public surface is strongly typed even when
/// (later) the implementation must be dynamic.
public struct SwiftParameter: Equatable {
    public var label: String?
    public var name: String
    public var type: SwiftType
}

public struct APIFunction: Equatable {
    public var isPublic: Bool
    public var name: String
    public var parameters: [SwiftParameter]
    public var declaredReturn: SwiftType?
    public var isAsync: Bool
    public var doc: String?
    var source: FunctionDecl
}

public struct SwiftProperty: Equatable {
    public var name: String
    public var type: SwiftType
    public var doc: String?
}

public struct SwiftMethod: Equatable {
    public var name: String
    public var parameters: [SwiftParameter]
    public var returnType: SwiftType
    public var isAsync: Bool
    public var isThrowing: Bool
    public var doc: String?
}

public struct SwiftStruct: Equatable {
    public var isPublic: Bool
    public var name: String
    public var properties: [SwiftProperty]
    public var doc: String?
}

public struct SwiftProtocolDecl: Equatable {
    public var isPublic: Bool
    public var name: String
    public var properties: [SwiftProperty]
    public var methods: [SwiftMethod]
    public var doc: String?
}

public struct SwiftEnumCase: Equatable {
    public var name: String
    public var rawValue: String?
    public var associated: SwiftType?
}

public struct SwiftEnumDecl: Equatable {
    public var isPublic: Bool
    public var name: String
    public var conformances: [String]
    public var cases: [SwiftEnumCase]
    public var doc: String?
}

public enum APITypeDecl: Equatable {
    case structDecl(SwiftStruct)
    case protocolDecl(SwiftProtocolDecl)
    case enumDecl(SwiftEnumDecl)
}

/// The Swift-facing API model recovered from the program's exports and types.
public struct APIModel: Equatable {
    public var functions: [APIFunction]
    public var types: [APITypeDecl]
}

public enum APIRecovery {
    public static func recover(_ program: Program) -> APIModel {
        var functions: [APIFunction] = []
        var types: [APITypeDecl] = []
        for declaration in program.declarations {
            switch declaration {
            case let .function(function):
                functions.append(recoverFunction(function))
            case let .interfaceDecl(interface):
                types.append(recoverInterface(interface))
            case let .typeAlias(alias):
                types.append(recoverTypeAlias(alias))
            }
        }
        return APIModel(functions: functions, types: types)
    }

    private static func recoverFunction(_ function: FunctionDecl) -> APIFunction {
        let parameters = function.parameters.map {
            SwiftParameter(label: "_", name: Naming.swiftIdentifier($0.name),
                           type: TypeMapper.map($0.type, optional: $0.optional))
        }
        return APIFunction(
            isPublic: function.isExported,
            name: Naming.swiftIdentifier(function.name),
            parameters: parameters,
            declaredReturn: function.returnType.map { TypeMapper.map($0) },
            isAsync: function.isAsync,
            doc: function.doc,
            source: function)
    }

    private static func recoverInterface(_ interface: InterfaceDecl) -> APITypeDecl {
        var properties: [SwiftProperty] = []
        var methods: [SwiftMethod] = []
        for member in interface.members {
            switch member {
            case let .property(name, type, optional, doc):
                properties.append(SwiftProperty(name: Naming.swiftIdentifier(name),
                                                type: TypeMapper.map(type, optional: optional), doc: doc))
            case let .method(name, parameters, returnType, doc):
                let (mapped, isAsync) = recoverReturn(returnType)
                let swiftParameters = parameters.map {
                    SwiftParameter(label: "_", name: Naming.swiftIdentifier($0.name),
                                   type: TypeMapper.map($0.type, optional: $0.optional))
                }
                methods.append(SwiftMethod(name: Naming.swiftIdentifier(name),
                                           parameters: swiftParameters, returnType: mapped,
                                           isAsync: isAsync, isThrowing: isAsync, doc: doc))
            }
        }
        if methods.isEmpty {
            return .structDecl(SwiftStruct(isPublic: interface.isExported, name: interface.name,
                                           properties: properties, doc: interface.doc))
        }
        return .protocolDecl(SwiftProtocolDecl(isPublic: interface.isExported, name: interface.name,
                                               properties: properties, methods: methods, doc: interface.doc))
    }

    /// A `Promise<T>` return becomes `async throws -> T`, matching Swift concurrency.
    private static func recoverReturn(_ returnType: TypeRef?) -> (SwiftType, isAsync: Bool) {
        if case let .generic("Promise", arguments)? = returnType {
            return (arguments.first.map { TypeMapper.map($0) } ?? .void, true)
        }
        return (TypeMapper.map(returnType), false)
    }

    private static func recoverTypeAlias(_ alias: TypeAliasDecl) -> APITypeDecl {
        let allStrings = alias.union.allSatisfy {
            if case .stringLiteral = $0 { return true }; return false
        }
        if allStrings {
            let cases = alias.union.compactMap { member -> SwiftEnumCase? in
                guard case let .stringLiteral(value) = member else { return nil }
                let name = Naming.caseName(value)
                return SwiftEnumCase(name: name, rawValue: name == value ? nil : value, associated: nil)
            }
            return .enumDecl(SwiftEnumDecl(isPublic: alias.isExported, name: alias.name,
                                           conformances: ["String", "Codable", "Sendable"],
                                           cases: cases, doc: alias.doc))
        }
        let cases = alias.union.map { member -> SwiftEnumCase in
            switch member {
            case let .stringLiteral(value):
                return SwiftEnumCase(name: Naming.caseName(value), rawValue: nil, associated: nil)
            case let .type(type):
                let mapped = TypeMapper.map(type)
                return SwiftEnumCase(name: Naming.caseName(forType: mapped), rawValue: nil, associated: mapped)
            }
        }
        return .enumDecl(SwiftEnumDecl(isPublic: alias.isExported, name: alias.name,
                                       conformances: ["Sendable"], cases: cases, doc: alias.doc))
    }
}

/// Lowers the recovered model to Swift source. Tracks whether the dynamic runtime
/// is needed so the emitter only ships it when used (spec §50).
public final class CodeGenerator {
    private let model: APIModel
    private var returnTypes: [String: SwiftType] = [:]
    public private(set) var usesRuntime = false

    public init(_ model: APIModel) {
        self.model = model
        // Resolve return types up front so calls can be typed.
        for function in model.functions {
            returnTypes[function.name] = function.declaredReturn ?? inferReturn(function)
        }
    }

    public func generate() -> String {
        if modelHasDynamicTypes() { usesRuntime = true }
        let types = model.types.map(render(type:)).joined(separator: "\n\n")
        let functions = model.functions.map(render).joined(separator: "\n\n")
        return [types, functions].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// Whether any public signature references `JSValue`, so the runtime must ship.
    private func modelHasDynamicTypes() -> Bool {
        for function in model.functions {
            if function.parameters.contains(where: { $0.type.isDynamic }) { return true }
            if (returnTypes[function.name] ?? .void).isDynamic { return true }
        }
        for type in model.types {
            switch type {
            case let .structDecl(structure):
                if structure.properties.contains(where: { $0.type.isDynamic }) { return true }
            case let .protocolDecl(proto):
                if proto.properties.contains(where: { $0.type.isDynamic }) { return true }
                if proto.methods.contains(where: {
                    $0.returnType.isDynamic || $0.parameters.contains { $0.type.isDynamic }
                }) { return true }
            case let .enumDecl(enumeration):
                if enumeration.cases.contains(where: { $0.associated?.isDynamic ?? false }) { return true }
            }
        }
        return false
    }

    // MARK: - Types

    private func render(type: APITypeDecl) -> String {
        switch type {
        case let .structDecl(structure): return renderStruct(structure)
        case let .protocolDecl(proto): return renderProtocol(proto)
        case let .enumDecl(enumeration): return renderEnum(enumeration)
        }
    }

    private func docLines(_ doc: String?) -> [String] {
        guard let doc else { return [] }
        return doc.split(separator: "\n", omittingEmptySubsequences: false).map { "/// \($0)" }
    }

    private func renderStruct(_ structure: SwiftStruct) -> String {
        let visibility = structure.isPublic ? "public " : ""
        var lines = docLines(structure.doc)
        lines.append("\(visibility)struct \(structure.name): Codable, Sendable {")
        for property in structure.properties {
            lines += docLines(property.doc).map { "    \($0)" }
            lines.append("    \(visibility)var \(property.name): \(property.type.swiftName)")
        }
        // A public struct needs an explicit public memberwise init.
        if structure.isPublic && !structure.properties.isEmpty {
            let params = structure.properties.map { property -> String in
                let defaultValue = isOptional(property.type) ? " = nil" : ""
                return "\(property.name): \(property.type.swiftName)\(defaultValue)"
            }.joined(separator: ", ")
            lines.append("")
            lines.append("    public init(\(params)) {")
            for property in structure.properties {
                lines.append("        self.\(property.name) = \(property.name)")
            }
            lines.append("    }")
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    private func renderProtocol(_ proto: SwiftProtocolDecl) -> String {
        let visibility = proto.isPublic ? "public " : ""
        var lines = docLines(proto.doc)
        lines.append("\(visibility)protocol \(proto.name): Sendable {")
        for property in proto.properties {
            lines.append("    var \(property.name): \(property.type.swiftName) { get }")
        }
        for method in proto.methods {
            let params = method.parameters.map { parameter -> String in
                let label = parameter.label.map { "\($0) " } ?? ""
                return "\(label)\(parameter.name): \(parameter.type.swiftName)"
            }.joined(separator: ", ")
            let effects = [method.isAsync ? "async" : nil, method.isThrowing ? "throws" : nil]
                .compactMap { $0 }.joined(separator: " ")
            let effectClause = effects.isEmpty ? "" : " \(effects)"
            let returnClause = method.returnType == .void ? "" : " -> \(method.returnType.swiftName)"
            lines += docLines(method.doc).map { "    \($0)" }
            lines.append("    func \(method.name)(\(params))\(effectClause)\(returnClause)")
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    private func renderEnum(_ enumeration: SwiftEnumDecl) -> String {
        let visibility = enumeration.isPublic ? "public " : ""
        let conformance = enumeration.conformances.isEmpty ? "" : ": \(enumeration.conformances.joined(separator: ", "))"
        var lines = docLines(enumeration.doc)
        lines.append("\(visibility)enum \(enumeration.name)\(conformance) {")
        for enumCase in enumeration.cases {
            if let associated = enumCase.associated {
                lines.append("    case \(enumCase.name)(\(associated.swiftName))")
            } else if let rawValue = enumCase.rawValue {
                lines.append("    case \(enumCase.name) = \"\(rawValue)\"")
            } else {
                lines.append("    case \(enumCase.name)")
            }
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    private func isOptional(_ type: SwiftType) -> Bool {
        if case .optional = type { return true }
        return false
    }

    // MARK: - Functions

    private func render(_ function: APIFunction) -> String {
        var lines: [String] = []
        if let doc = function.doc {
            for line in doc.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("/// \(line)")
            }
        }

        var env: [String: SwiftType] = [:]
        let parameterList = function.parameters.map { parameter -> String in
            env[parameter.name] = parameter.type
            let label = parameter.label.map { "\($0) " } ?? ""
            return "\(label)\(parameter.name): \(parameter.type.swiftName)"
        }.joined(separator: ", ")

        let returnType = returnTypes[function.name] ?? .void
        let visibility = function.isPublic ? "public " : ""
        let asyncKeyword = function.isAsync ? " async" : ""
        let returnClause = returnType == .void ? "" : " -> \(returnType.swiftName)"
        let signature = "\(visibility)func \(function.name)(\(parameterList))\(asyncKeyword)\(returnClause)"

        let body = lowerBody(function.source.body, returnType: returnType, env: env)
        if body.count == 1 && !body[0].contains("\n") {
            lines.append("\(signature) { \(body[0]) }")
        } else {
            lines.append("\(signature) {")
            for statement in body { lines.append("    \(statement)") }
            lines.append("}")
        }
        return lines.joined(separator: "\n")
    }

    private func inferReturn(_ function: APIFunction) -> SwiftType {
        var env: [String: SwiftType] = [:]
        for parameter in function.parameters { env[parameter.name] = parameter.type }
        var found: SwiftType?
        for statement in function.source.body {
            if case let .returnStmt(expression?) = statement {
                let type = typeOf(expression, env: env)
                if let existing = found, existing != type { return .jsValue }
                found = type
            }
        }
        return found ?? .void
    }

    // MARK: - Statement lowering

    private func lowerBody(_ statements: [Statement], returnType: SwiftType, env: [String: SwiftType]) -> [String] {
        // A single valued return becomes an implicit return, matching idiomatic Swift.
        if statements.count == 1, case let .returnStmt(expression?) = statements[0] {
            return [emit(expression, env: env).code]
        }
        var env = env
        return statements.flatMap { lower($0, env: &env) }
    }

    private func lower(_ statement: Statement, env: inout [String: SwiftType]) -> [String] {
        switch statement {
        case let .returnStmt(expression):
            if let expression { return ["return \(emit(expression, env: env).code)"] }
            return ["return"]

        case let .expression(expression):
            return [emit(expression, env: env).code]

        case let .variable(kind, name, typeRef, value):
            let keyword = kind == .const ? "let" : "var"
            let identifier = Naming.swiftIdentifier(name)
            if let value {
                let lowered = emit(value, env: env)
                let annotation = typeRef.map { TypeMapper.map($0) } ?? lowered.type
                env[identifier] = annotation
                return ["\(keyword) \(identifier): \(annotation.swiftName) = \(lowered.code)"]
            }
            let annotation = typeRef.map { TypeMapper.map($0) } ?? .jsValue
            env[identifier] = annotation
            return ["\(keyword) \(identifier): \(annotation.swiftName)"]

        case let .ifStmt(condition, thenBody, elseBody):
            var lines = ["if \(emit(condition, env: env).code) {"]
            var thenEnv = env
            for statement in thenBody { lines += indent(lower(statement, env: &thenEnv)) }
            if let elseBody {
                lines.append("} else {")
                var elseEnv = env
                for statement in elseBody { lines += indent(lower(statement, env: &elseEnv)) }
            }
            lines.append("}")
            return lines

        case .throwStmt:
            return ["// throw (not supported in typed lowering)"]

        default:
            // Control flow / destructuring — browser-tier constructs the typed
            // lowering path does not emit; the interpreter runs them.
            return ["// (statement not supported in typed lowering; use dynamic mode)"]
        }
    }

    private func indent(_ lines: [String]) -> [String] {
        lines.map { "    \($0)" }
    }

    // MARK: - Expression lowering

    private func emit(_ expression: Expression, env: [String: SwiftType]) -> (code: String, type: SwiftType) {
        switch expression {
        case let .number(value):
            let code = value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
            return (code, .double)

        case let .string(value):
            return ("\"\(escape(value))\"", .string)

        case let .templateLiteral(quasis, expressions):
            // `a${x}b` → a Swift interpolated string "a\(x)b".
            var literal = "\""
            for (offset, quasi) in quasis.enumerated() {
                literal += escape(quasi)
                if offset < expressions.count {
                    literal += "\\(\(emit(expressions[offset], env: env).code))"
                }
            }
            literal += "\""
            return (literal, .string)

        case let .boolean(value):
            return (value ? "true" : "false", .bool)

        case .nullLiteral, .undefinedLiteral:
            usesRuntime = true
            return (".undefined", .jsValue)

        case let .identifier(name):
            let identifier = Naming.swiftIdentifier(name)
            return (identifier, env[identifier] ?? .jsValue)

        case let .unary(op, operand):
            let inner = emit(operand, env: env)
            let type: SwiftType = op == "!" ? .bool : inner.type
            return ("\(op)\(inner.code)", type)

        case let .binary(op, left, right):
            return emitBinary(op: op, left: left, right: right, env: env)

        case let .ternary(condition, thenValue, elseValue):
            let c = emit(condition, env: env)
            let t = emit(thenValue, env: env)
            let e = emit(elseValue, env: env)
            return ("(\(c.code) ? \(t.code) : \(e.code))", t.type)

        case let .call(callee, arguments):
            let calleeCode = emit(callee, env: env)
            let args = arguments.map { emit($0, env: env).code }.joined(separator: ", ")
            var type: SwiftType = .jsValue
            if case let .identifier(name) = callee { type = returnTypes[Naming.swiftIdentifier(name)] ?? .jsValue }
            return ("\(calleeCode.code)(\(args))", type)

        case let .member(object, property):
            let base = emit(object, env: env)
            if property == "length", case .string = base.type { return ("\(base.code).count", .int) }
            if property == "length", case .array = base.type { return ("\(base.code).count", .int) }
            usesRuntime = true
            return ("\(base.code).\(Naming.swiftIdentifier(property))", .jsValue)

        case let .index(object, indexExpr):
            let base = emit(object, env: env)
            let indexed = emit(indexExpr, env: env)
            if case let .array(element) = base.type {
                return ("\(base.code)[Int(\(indexed.code))]", element)
            }
            return ("\(base.code)[\(indexed.code)]", .jsValue)

        case let .array(elements):
            if elements.contains(where: { if case .spread = $0 { return true }; return false }) {
                usesRuntime = true
                let parts = elements.map { element -> String in
                    if case let .spread(inner) = element { return "(\(emit(inner, env: env).code)).spreadElements()" }
                    return "JSValue.array([\(emit(element, env: env).code)])"
                }
                return ("JSValue.concat([\(parts.joined(separator: ", "))])", .jsValue)
            }
            let lowered = elements.map { emit($0, env: env) }
            let elementType = lowered.first?.type ?? .jsValue
            let code = "[\(lowered.map(\.code).joined(separator: ", "))]"
            return (code, .array(elementType))

        case let .regex(pattern, flags):
            usesRuntime = true
            return ("JSValue.regexLiteral(\"\(escape(pattern))\", \"\(escape(flags))\")", .jsValue)

        case let .optionalLink(inner):
            usesRuntime = true
            return ("(try \(emit(inner, env: env).code).optionalLink())", .jsValue)

        case let .optionalChain(inner):
            usesRuntime = true
            return ("JSValue.optionalChain({ \(emit(inner, env: env).code) })", .jsValue)

        default:
            // Closures / object literals / await / new / mutation / super are
            // dynamic constructs; the typed lowering path degrades them to the
            // JSValue runtime (use expression/Code-node mode).
            usesRuntime = true
            return ("JSValue.undefined", .jsValue)
        }
    }

    private func emitBinary(op: String, left: Expression, right: Expression, env: [String: SwiftType]) -> (String, SwiftType) {
        let l = emit(left, env: env)
        let r = emit(right, env: env)

        switch op {
        case "===": return ("\(l.code) == \(r.code)", .bool)
        case "!==": return ("\(l.code) != \(r.code)", .bool)
        case "==", "!=", "<", "<=", ">", ">=":
            return ("\(l.code) \(op) \(r.code)", .bool)
        case "&&", "||":
            return ("\(l.code) \(op) \(r.code)", .bool)
        case "%":
            if l.type == .double || r.type == .double {
                return ("\(l.code).truncatingRemainder(dividingBy: \(r.code))", .double)
            }
            return ("\(l.code) % \(r.code)", .int)
        case "+":
            if l.type == .string || r.type == .string {
                return ("\(l.code) + \(r.code)", .string)
            }
            return ("\(l.code) + \(r.code)", .double)
        default: // - * /
            return ("\(l.code) \(op) \(r.code)", .double)
        }
    }

    // MARK: - Typing helper (for return inference)

    private func typeOf(_ expression: Expression, env: [String: SwiftType]) -> SwiftType {
        emit(expression, env: env).type
    }

    private func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}

/// Identifier hygiene: rename JS identifiers that collide with Swift keywords.
public enum Naming {
    private static let reserved: Set<String> = [
        "func", "class", "struct", "enum", "protocol", "extension", "return", "if",
        "else", "for", "while", "in", "let", "var", "default", "switch", "case",
        "where", "guard", "defer", "throw", "throws", "try", "catch", "as", "is",
        "self", "super", "init", "deinit", "nil", "true", "false", "public",
        "private", "internal", "static", "import", "operator", "associatedtype",
        "repeat", "do",
    ]

    public static func swiftIdentifier(_ name: String) -> String {
        reserved.contains(name) ? "`\(name)`" : name
    }

    /// A Swift enum case name for a string-literal value. Non-identifier values
    /// (`"tool-call"`) become camelCase (`toolCall`) and keep their raw value.
    public static func caseName(_ value: String) -> String {
        let parts = value.split(whereSeparator: { !($0.isLetter || $0.isNumber) })
        guard let first = parts.first else { return "_empty" }
        var name = first.lowercased()
        for part in parts.dropFirst() {
            name += part.prefix(1).uppercased() + part.dropFirst()
        }
        if let leading = name.first, leading.isNumber { name = "_" + name }
        return swiftIdentifier(name)
    }

    public static func caseName(forType type: SwiftType) -> String {
        switch type {
        case .string: return "string"
        case .double, .int: return "number"
        case .bool: return "boolean"
        case .array: return "array"
        case .dictionary: return "object"
        case let .named(name): return caseName(name)
        case let .optional(wrapped): return caseName(forType: wrapped)
        default: return "value"
        }
    }
}

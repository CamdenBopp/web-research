// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Lowers a JS expression (or statement body) to Swift of type `JSValue`, through
/// the dynamic runtime. This compiles n8n expressions and Code-node bodies to
/// native Swift instead of evaluating JavaScript. Closure parameters and locals
/// resolve to Swift bindings; free variables (`$json`, `items`) resolve against
/// the context. Unsupported constructs throw (spec §5).
public final class DynamicLowering {
    public let contextExpression: String
    /// Set when the lowered code awaits (e.g. `fetch`), so the wrapper is `async`.
    public private(set) var usesAsync = false

    public init(contextExpression: String = "ctx") {
        self.contextExpression = contextExpression
    }

    private static let globals: Set<String> = [
        "Math", "JSON", "Object", "Number", "String", "Boolean", "Array", "console",
    ]

    /// Every method name the emitted runtime implements (on strings, arrays,
    /// numbers, regexes) plus the item helpers a host supplies (`$input.all()`).
    /// A call to any other name is declined at compile time rather than
    /// evaluating to `undefined` at run time.
    private static let runtimeMethods: Set<String> = [
        // string
        "toUpperCase", "toLowerCase", "trim", "toString", "includes", "startsWith", "endsWith",
        "split", "replace", "replaceAll", "match", "slice", "substring",
        // array
        "join", "indexOf", "reverse", "sort", "map", "filter", "find", "some", "every", "forEach", "reduce",
        // number
        "toFixed", "toLocaleString",
        // regex
        "test",
        // n8n item helpers on host-supplied objects
        "all", "first", "last",
    ]

    // MARK: - Statements (Code-node / block-arrow bodies)

    /// Lowers a statement list into the lines of a Swift function body returning
    /// `JSValue` (an implicit `return .undefined` is appended when needed).
    public func lowerFunctionBody(_ statements: [Statement]) throws -> [String] {
        try lowerStatements(statements, [])
    }

    private func lowerStatements(_ statements: [Statement], _ locals: Set<String>) throws -> [String] {
        var locals = locals
        var lines: [String] = []
        var hasReturn = false
        for statement in statements {
            switch statement {
            case let .returnStmt(expression):
                hasReturn = true
                lines.append(try expression.map { "return \(try lower($0, locals))" } ?? "return .undefined")

            case let .expression(expression):
                lines.append("_ = \(try lower(expression, locals))")

            case let .variable(kind, name, _, value):
                let identifier = Naming.swiftIdentifier(name)
                let rhs = try value.map { try lower($0, locals) } ?? ".undefined"
                locals.insert(name)
                let keyword = kind == .const ? "let" : "var"
                lines.append("\(keyword) \(identifier): JSValue = \(rhs)")

            case let .ifStmt(condition, thenBody, elseBody):
                lines.append("if \(try lower(condition, locals)).isTruthy {")
                lines += try lowerStatements(thenBody, locals).map { "    \($0)" }
                if let elseBody {
                    lines.append("} else {")
                    lines += try lowerStatements(elseBody, locals).map { "    \($0)" }
                }
                lines.append("}")

            case .throwStmt:
                throw CompilerError.sema("`throw` is not supported in transpiled closures yet")

            default:
                // Browser-tier control flow / destructuring: the interpreter runs
                // these; the transpiler doesn't lower them to Swift (yet).
                throw CompilerError.sema("this statement is not supported in transpiled closures yet")
            }
        }
        if !hasReturn { lines.append("return .undefined") }
        return lines
    }

    // MARK: - Expressions

    public func lower(_ expression: Expression, _ locals: Set<String> = []) throws -> String {
        switch expression {
        case let .number(value):
            let literal = value == value.rounded() && abs(value) < 1e15 ? String(Int(value)) : String(value)
            return "JSValue.number(\(literal))"
        case let .string(value):
            return "JSValue.string(\"\(escape(value))\")"

        case let .templateLiteral(quasis, expressions):
            // `a${x}b` → JSValue.string("a" + (x).toStringJS() + "b"). Empty quasis
            // are dropped; a template with no interpolation is just its one quasi.
            var parts: [String] = []
            for (offset, quasi) in quasis.enumerated() {
                if !quasi.isEmpty { parts.append("\"\(escape(quasi))\"") }
                if offset < expressions.count {
                    parts.append("(\(try lower(expressions[offset], locals))).toStringJS()")
                }
            }
            if parts.isEmpty { return "JSValue.string(\"\")" }
            return "JSValue.string(\(parts.joined(separator: " + ")))"

        case let .boolean(value):
            return "JSValue.bool(\(value))"
        case .nullLiteral:
            return "JSValue.null"
        case .undefinedLiteral:
            return "JSValue.undefined"

        case let .identifier(name):
            if locals.contains(name) { return Naming.swiftIdentifier(name) }
            if Self.globals.contains(name) { return "JSValue.undefined" }
            return "(\(contextExpression)[\"\(name)\"] ?? .undefined)"

        case let .array(elements):
            if elements.contains(where: { if case .spread = $0 { return true }; return false }) {
                // [a, ...xs, b] → concat([array([a]), xs.spreadElements(), array([b])])
                let parts = try elements.map { element -> String in
                    if case let .spread(inner) = element { return "(\(try lower(inner, locals))).spreadElements()" }
                    return "JSValue.array([\(try lower(element, locals))])"
                }
                return "JSValue.concat([\(parts.joined(separator: ", "))])"
            }
            let lowered = try elements.map { try lower($0, locals) }
            return "JSValue.array([\(lowered.joined(separator: ", "))])"

        case let .object(entries):
            if entries.isEmpty { return "JSValue.object([:])" }
            if entries.contains(where: { if case .spread = $0.value { return true }; return false }) {
                // { ...a, k: v } → object([:]).merging(a).setting("k", v), in source order.
                var code = "JSValue.object([:])"
                for entry in entries {
                    if case let .spread(inner) = entry.value {
                        code += ".merging(\(try lower(inner, locals)))"
                    } else {
                        code += ".setting(\"\(escape(entry.key))\", \(try lower(entry.value, locals)))"
                    }
                }
                return code
            }
            let pairs = try entries.map { "\"\(escape($0.key))\": \(try lower($0.value, locals))" }
            return "JSValue.object([\(pairs.joined(separator: ", "))])"

        case let .regex(pattern, flags):
            // Validate at compile time so a bad pattern fails loud here, not at run time.
            do { _ = try NSRegularExpression(pattern: pattern) } catch {
                throw CompilerError.sema("invalid regular expression /\(pattern)/\(flags): \(error.localizedDescription)")
            }
            return "JSValue.regexLiteral(\"\(escape(pattern))\", \"\(escape(flags))\")"

        case .spread:
            throw CompilerError.sema("spread (`...`) is only valid inside an array or object literal")

        case let .member(object, property):
            if case let .identifier(name) = object, Self.globals.contains(name) {
                return try globalConstant(name, property)
            }
            return "\(try lower(object, locals)).member(\"\(property)\")"

        case let .index(object, index):
            return "\(try lower(object, locals)).index(\(try lower(index, locals)))"

        case let .unary(op, operand):
            let inner = try lower(operand, locals)
            switch op {
            case "!": return "\(inner).not()"
            case "-": return "\(inner).negated()"
            case "+": return "JSValue.number(\(inner).toNumber())"
            default: throw CompilerError.sema("unsupported unary operator \"\(op)\"")
            }

        case let .binary(op, left, right):
            return try lowerBinary(op, left, right, locals)

        case let .ternary(condition, thenValue, elseValue):
            return "(\(try lower(condition, locals)).isTruthy ? \(try lower(thenValue, locals)) : \(try lower(elseValue, locals)))"

        case let .awaitExpr(inner):
            usesAsync = true
            return "(await \(try lower(inner, locals)))"

        case let .optionalLink(inner):
            return "(try \(try lower(inner, locals)).optionalLink())"

        case let .optionalChain(inner):
            return "JSValue.optionalChain({ \(try lower(inner, locals)) })"

        case .newExpr:
            throw CompilerError.sema("`new` is not supported yet")

        case let .arrow(parameters, body, _, _):
            return try lowerArrow(parameters, body, locals)

        case let .call(callee, arguments):
            return try lowerCall(callee, arguments, locals)

        default:
            // Browser-tier expressions (mutation, `this`, user constructors, super):
            // the interpreter evaluates these; the transpiler doesn't lower them.
            throw CompilerError.sema("this expression is not supported in transpiled closures yet")
        }
    }

    private func lowerArrow(_ parameters: [Parameter], _ body: ArrowBody, _ locals: Set<String>) throws -> String {
        // The transpiler lowers only simple named params (no destructuring/default/rest).
        let names = parameters.map(\.name)
        let inner = locals.union(names)
        var lines: [String] = []
        for (index, name) in names.enumerated() where !name.isEmpty {
            lines.append("let \(Naming.swiftIdentifier(name)) = _args.count > \(index) ? _args[\(index)] : .undefined")
        }
        switch body {
        case let .expression(expression):
            lines.append("return \(try lower(expression, inner))")
        case let .block(statements):
            lines += try lowerStatements(statements, inner)
        }
        let bodyText = lines.map { "        \($0)" }.joined(separator: "\n")
        return "JSValue.function(JSFunction { _args in\n\(bodyText)\n    })"
    }

    private func lowerBinary(_ op: String, _ left: Expression, _ right: Expression, _ locals: Set<String>) throws -> String {
        let l = try lower(left, locals)
        let r = try lower(right, locals)
        switch op {
        case "+", "-", "*", "/", "%": return "(\(l) \(op) \(r))"
        case "<": return "\(l).lt(\(r))"
        case "<=": return "\(l).lte(\(r))"
        case ">": return "\(l).gt(\(r))"
        case ">=": return "\(l).gte(\(r))"
        case "==": return "\(l).eq(\(r))"
        case "!=": return "\(l).neq(\(r))"
        case "===": return "\(l).strictEq(\(r))"
        case "!==": return "\(l).strictNeq(\(r))"
        case "&&": return "\(l).and(\(r))"
        case "||": return "\(l).or(\(r))"
        case "??": return "\(l).nullish(\(r))"
        default: throw CompilerError.sema("unsupported operator \"\(op)\"")
        }
    }

    private func lowerCall(_ callee: Expression, _ arguments: [Expression], _ locals: Set<String>) throws -> String {
        let loweredArgs = try arguments.map { try lower($0, locals) }
        let argList = loweredArgs.joined(separator: ", ")

        // Global object methods.
        if case let .member(object, method) = callee, case let .identifier(name) = object,
           Self.globals.contains(name) {
            switch name {
            case "Math":
                let supported: Set<String> = ["round", "floor", "ceil", "abs", "sqrt", "pow", "max", "min", "random"]
                guard supported.contains(method) else { throw CompilerError.sema("unsupported Math.\(method)") }
                return "JSMath.\(method)([\(argList)])"
            case "JSON":
                guard method == "stringify" || method == "parse" else { throw CompilerError.sema("unsupported JSON.\(method)") }
                return "JSJSON.\(method)([\(argList)])"
            case "Object":
                let supported: Set<String> = ["keys", "values", "entries"]
                guard supported.contains(method) else { throw CompilerError.sema("unsupported Object.\(method)") }
                return "JSObjectGlobal.\(method)([\(argList)])"
            case "console":
                guard method == "log" || method == "error" || method == "warn" else { throw CompilerError.sema("unsupported console.\(method)") }
                return "JSConsole.log([\(argList)])"
            default:
                throw CompilerError.sema("unsupported global \(name).\(method)")
            }
        }

        // Instance method call: value.method(args). Names the runtime doesn't
        // implement anywhere are declined here, so a compiled automation can't
        // silently evaluate `xs.sort()` to `undefined`.
        if case let .member(object, method) = callee {
            // Lower the receiver first so its own problem (`new Date()`, …) is the
            // diagnostic, not the method called on it.
            let receiver = try lower(object, locals)
            guard Self.runtimeMethods.contains(method) else {
                throw CompilerError.sema("method `\(method)` is not implemented by the runtime")
            }
            return "\(receiver).call(\"\(method)\", [\(argList)])"
        }

        // Free identifiers: conversions, fetch, or a value that is itself a function.
        if case let .identifier(name) = callee {
            switch name {
            case "String": return "JSValue.string(\((loweredArgs.first ?? "JSValue.undefined")).toStringJS())"
            case "Number": return "JSValue.number(\((loweredArgs.first ?? "JSValue.undefined")).toNumber())"
            case "Boolean": return "JSValue.bool(\((loweredArgs.first ?? "JSValue.undefined")).isTruthy)"
            case "fetch": usesAsync = true; return "JSFetch.fetch([\(argList)])"
            default:
                if locals.contains(name) || !Self.globals.contains(name) {
                    return "\(try lower(.identifier(name), locals)).invoke([\(argList)])"
                }
                throw CompilerError.sema("unsupported function call \"\(name)\"")
            }
        }

        // Calling any other expression that evaluates to a function.
        return "\(try lower(callee, locals)).invoke([\(argList)])"
    }

    private func globalConstant(_ object: String, _ property: String) throws -> String {
        switch (object, property) {
        case ("Math", "PI"): return "JSValue.number(Double.pi)"
        case ("Math", "E"): return "JSValue.number(M_E)"
        default: throw CompilerError.sema("unsupported member \(object).\(property)")
        }
    }

    private func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }
}

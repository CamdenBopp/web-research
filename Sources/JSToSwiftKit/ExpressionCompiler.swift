// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// Compiles n8n-style expression strings ahead of time into native Swift, so a
/// workflow's expressions run as compiled Swift instead of being evaluated in
/// JavaScriptCore (spec §65–66, §106).
///
/// An expression like `=Total: {{ $json.amount * 1.1 }}` becomes a Swift function
/// `(_ ctx: [String: JSValue]) -> JSValue` using the dynamic runtime. A bare
/// `{{ … }}` preserves the expression's real type; a mixed template yields a
/// string, matching n8n.
public enum ExpressionCompiler {
    private enum Segment {
        case literal(String)
        case expression(String)
    }

    /// The Swift `JSValue` expression for one n8n expression string.
    public static func compileBody(_ expression: String, using lowering: DynamicLowering = DynamicLowering()) throws -> String {
        let source = expression.hasPrefix("=") ? String(expression.dropFirst()) : expression
        let segments = split(source)

        // A single bare `{{ … }}` keeps its real type.
        if segments.count == 1, case let .expression(code) = segments[0] {
            return try lowering.lower(Parser.parseExpressionSource(code))
        }
        // Otherwise concatenate into a string.
        var parts: [String] = []
        for segment in segments {
            switch segment {
            case let .literal(text) where !text.isEmpty:
                parts.append("\"\(escape(text))\"")
            case .literal:
                continue
            case let .expression(code):
                let lowered = try lowering.lower(Parser.parseExpressionSource(code))
                parts.append("(\(lowered)).toStringJS()")
            }
        }
        if parts.isEmpty { return "JSValue.string(\"\")" }
        return "JSValue.string(\(parts.joined(separator: " + ")))"
    }

    /// A named Swift function wrapping the compiled expression.
    public static func compileFunction(_ expression: String, name: String = "evaluate") throws -> String {
        let lowering = DynamicLowering(contextExpression: "ctx")
        let body = try compileBody(expression, using: lowering)
        let asyncKeyword = lowering.usesAsync ? " async" : ""
        return """
        func \(name)(_ ctx: [String: JSValue])\(asyncKeyword) -> JSValue {
            \(body)
        }
        """
    }

    /// Compiles a Code-node body (a statement list, with `items` in the context)
    /// into a Swift function.
    public static func compileCode(_ body: String, name: String = "run") throws -> String {
        let lowering = DynamicLowering(contextExpression: "ctx")
        let lines = try lowering.lowerFunctionBody(Parser.parseStatements(body))
        let asyncKeyword = lowering.usesAsync ? " async" : ""
        let indented = lines.map { "    \($0)" }.joined(separator: "\n")
        return "func \(name)(_ ctx: [String: JSValue])\(asyncKeyword) -> JSValue {\n\(indented)\n}"
    }

    // MARK: - Template splitting

    private static func split(_ source: String) -> [Segment] {
        var segments: [Segment] = []
        var literal = ""
        let characters = Array(source)
        var index = 0
        while index < characters.count {
            if characters[index] == "{" && index + 1 < characters.count && characters[index + 1] == "{" {
                if !literal.isEmpty { segments.append(.literal(literal)); literal = "" }
                index += 2
                var expression = ""
                while index < characters.count,
                      !(characters[index] == "}" && index + 1 < characters.count && characters[index + 1] == "}") {
                    expression.append(characters[index]); index += 1
                }
                index += 2 // consume }}
                segments.append(.expression(expression.trimmingCharacters(in: .whitespaces)))
            } else {
                literal.append(characters[index]); index += 1
            }
        }
        if !literal.isEmpty { segments.append(.literal(literal)) }
        return segments
    }

    private static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}

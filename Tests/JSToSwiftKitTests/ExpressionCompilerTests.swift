// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import Testing
@testable import JSToSwiftKit

@Suite("Expression lowering (golden)")
struct ExpressionLoweringTests {
    @Test("a bare expression keeps its typed form")
    func bareExpression() throws {
        let body = try ExpressionCompiler.compileBody("={{ $json.total * 1.1 }}")
        #expect(body == "((ctx[\"$json\"] ?? .undefined).member(\"total\") * JSValue.number(1.1))")
    }

    @Test("a mixed template concatenates into a string")
    func template() throws {
        let body = try ExpressionCompiler.compileBody("=Hi {{ $json.name }}!")
        #expect(body == "JSValue.string(\"Hi \" + ((ctx[\"$json\"] ?? .undefined).member(\"name\")).toStringJS() + \"!\")")
    }

    @Test("unsupported syntax fails loud")
    func unsupported() {
        #expect(throws: CompilerError.self) {
            _ = try ExpressionCompiler.compileBody("={{ new Date() }}") // `new` isn't supported yet
        }
    }

    @Test("a method the runtime doesn't implement is declined at compile time")
    func unknownMethodDeclined() {
        // Would otherwise compile to `.call("flatMap", …)` and silently yield undefined.
        #expect(throws: CompilerError.self) {
            _ = try ExpressionCompiler.compileBody("={{ $json.xs.flatMap(x => x) }}")
        }
    }
}

@Suite("Expression compile and run", .serialized)
struct ExpressionExecutionTests {
    private func evaluate(_ expression: String, context: String) throws -> String {
        let program = JSRuntime.source + "\n"
            + (try ExpressionCompiler.compileFunction(expression)) + "\n"
            + "print(evaluate(\(context)).toStringJS())\n"

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jstoswift-expr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("main.swift")
        let binaryURL = directory.appendingPathComponent("program")
        try program.write(to: sourceURL, atomically: true, encoding: .utf8)
        try run("/usr/bin/xcrun", ["swiftc", sourceURL.path, "-o", binaryURL.path])
        return try run(binaryURL.path, []).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    private func run(_ launchPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw CompilerError.sema("subprocess failed (\(process.terminationStatus)): \(text)")
        }
        return text
    }

    @Test("arithmetic with precedence")
    func arithmetic() throws {
        #expect(try evaluate("={{ 1 + 2 * 3 }}", context: "[:]") == "7")
    }

    @Test("member access and coerced multiplication")
    func memberMath() throws {
        // 100 * 1.5 == 150 exactly (unlike 1.1, which JS itself renders as
        // 110.00000000000001 — the runtime reproduces that faithfully).
        let result = try evaluate("={{ $json.total * 1.5 }}",
                                  context: #"["$json": .object(["total": .number(100)])]"#)
        #expect(result == "150")
    }

    @Test("string template")
    func stringTemplate() throws {
        let result = try evaluate("=Hi {{ $json.name }}!",
                                  context: #"["$json": .object(["name": .string("Ada")])]"#)
        #expect(result == "Hi Ada!")
    }

    @Test("string method call")
    func stringMethod() throws {
        let result = try evaluate("={{ $json.name.toUpperCase() }}",
                                  context: #"["$json": .object(["name": .string("ada")])]"#)
        #expect(result == "ADA")
    }

    @Test("ternary on a comparison")
    func ternary() throws {
        let ctx = #"["$json": .object(["amount": .number(240)])]"#
        let result = try evaluate("={{ $json.amount >= 100 ? 'priority' : 'standard' }}", context: ctx)
        #expect(result == "priority")
    }

    @Test("Math global and array index")
    func mathAndIndex() throws {
        #expect(try evaluate("={{ Math.round($json.x) }}",
                             context: #"["$json": .object(["x": .number(3.7)])]"#) == "4")
        #expect(try evaluate("={{ $json.items[1] }}",
                             context: #"["$json": .object(["items": .array([.string("a"), .string("b")])])]"#) == "b")
    }

    @Test("optional chaining short-circuits the whole chain at runtime")
    func optionalChaining() throws {
        // The lowering wraps the entire postfix chain, so `a?.b.c` is one unit.
        let body = try ExpressionCompiler.compileBody("={{ $json.a?.b.c }}")
        #expect(body == "JSValue.optionalChain({ (try (ctx[\"$json\"] ?? .undefined).member(\"a\").optionalLink()).member(\"b\").member(\"c\") })")

        // And at runtime a nullish base yields undefined instead of failing.
        let empty = #"["$json": .object([:])]"#
        #expect(try evaluate("={{ $json.missing?.deep }}", context: empty) == "undefined")
        #expect(try evaluate("={{ $json.missing?.a.b }}", context: empty) == "undefined")
        #expect(try evaluate("={{ $json.missing?.[0] }}", context: empty) == "undefined")
        // A present base is an ordinary access, method calls included.
        #expect(try evaluate("={{ $json.name?.toUpperCase() }}",
                             context: #"["$json": .object(["name": .string("ada")])]"#) == "ADA")
    }

    @Test("object and array spread compile and run")
    func spread() throws {
        // Objects with a spread lower to a merging/setting chain, in source order.
        let body = try ExpressionCompiler.compileBody("={{ {...$json, x: 1} }}")
        #expect(body == "JSValue.object([:]).merging((ctx[\"$json\"] ?? .undefined)).setting(\"x\", JSValue.number(1))")

        let ctx = #"["$json": .object(["a": .number(2)])]"#
        #expect(try evaluate("={{ ({...$json, x: 1}).x }}", context: ctx) == "1")
        #expect(try evaluate("={{ ({...$json, a: 99}).a }}", context: ctx) == "99")
        #expect(try evaluate("={{ ({a: 99, ...$json}).a }}", context: ctx) == "2")
        #expect(try evaluate("={{ [0, ...[1, 2], 3].length }}", context: "[:]") == "4")
    }

    @Test("regex literals compile and run")
    func regex() throws {
        #expect(try ExpressionCompiler.compileBody(#"={{ /a+/gi }}"#) == #"JSValue.regexLiteral("a+", "gi")"#)
        // The exact cleanup from gallery template 4295.
        let ctx = #"["$json": .object(["phone": .string("+1 (555) 010")])]"#
        #expect(try evaluate(#"={{ $json.phone.replace(/[^\d+]/g, '') }}"#, context: ctx) == "+1555010")
        #expect(try evaluate("={{ 'aXbX'.replace(/x/i, '-') }}", context: "[:]") == "a-bX")
        #expect(try evaluate("={{ /^ad/i.test('Ada') }}", context: "[:]") == "true")
        // A `/` after an operand is division, not a regex.
        #expect(try evaluate("={{ 10 / 2 }}", context: "[:]") == "5")
        // A bad pattern is rejected at compile time.
        #expect(throws: CompilerError.self) { _ = try ExpressionCompiler.compileBody("={{ 'x'.replace(/[/g, '') }}") }
    }

    @Test("a function stored on an object is callable as a method")
    func objectMethodCall() throws {
        // How `$input.all()` / `$('Node').first()` reach a host-supplied object at run time.
        let ctx = #"["obj": .object(["first": .function(JSFunction { _ in .string("yo") })])]"#
        #expect(try evaluate("={{ obj.first() }}", context: ctx) == "yo")
        // A name the runtime doesn't implement is declined at compile time — never
        // an `undefined` at run time.
        #expect(throws: CompilerError.self) { _ = try ExpressionCompiler.compileBody("={{ obj.nope() }}") }
    }

    @Test("sort with a comparator, toLocaleString, and non-trapping indices")
    func sortAndLocale() throws {
        #expect(try evaluate("={{ [3, 1, 2].sort((a, b) => a - b).join() }}", context: "[:]") == "1,2,3")
        #expect(try evaluate("={{ (1234567).toLocaleString() }}", context: "[:]") == "1,234,567")
        // A non-numeric index or a non-numeric slice argument must not trap the compiled code.
        #expect(try evaluate("={{ [1, 2]['x'] }}", context: "[:]") == "undefined")
        #expect(try evaluate("={{ 'abc'.slice('x') }}", context: "[:]") == "abc")
    }
}

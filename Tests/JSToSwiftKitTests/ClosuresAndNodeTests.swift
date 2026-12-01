// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import Testing
@testable import JSToSwiftKit

@Suite("Closures, Code nodes, and Node globals", .serialized)
struct ClosuresAndNodeTests {
    private func runSwift(_ program: String) throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jstoswift-p45-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("main.swift")
        let binaryURL = directory.appendingPathComponent("program")
        try program.write(to: sourceURL, atomically: true, encoding: .utf8)
        try shell("/usr/bin/xcrun", ["swiftc", sourceURL.path, "-o", binaryURL.path])
        return try shell(binaryURL.path, [])
    }

    /// Compiles a program to a binary but does not run it.
    private func compileOnly(_ program: String) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jstoswift-compile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("main.swift")
        try program.write(to: sourceURL, atomically: true, encoding: .utf8)
        try shell("/usr/bin/xcrun", ["swiftc", sourceURL.path, "-o", directory.appendingPathComponent("program").path])
    }

    @discardableResult
    private func shell(_ launchPath: String, _ arguments: [String]) throws -> String {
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

    private func code(_ body: String, ctx: String) throws -> String {
        let program = JSRuntime.source + "\n"
            + (try ExpressionCompiler.compileCode(body)) + "\n"
            + "print(run(\(ctx)).toStringJS())\n"
        return try runSwift(program).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test("Array.map with an arrow closure")
    func map() throws {
        let ctx = #"["items": .array([.object(["json": .object(["value": .number(5)])]), .object(["json": .object(["value": .number(10)])])])]"#
        #expect(try code("return items.map(i => i.json.value * 2);", ctx: ctx) == "10,20")
    }

    @Test("Array.filter with a comparison")
    func filter() throws {
        let ctx = #"["items": .array([.number(1), .number(2), .number(3), .number(4)])]"#
        #expect(try code("return items.filter(x => x > 2);", ctx: ctx) == "3,4")
    }

    @Test("Array.reduce with a two-argument arrow")
    func reduce() throws {
        let ctx = #"["items": .array([.number(1), .number(2), .number(3)])]"#
        #expect(try code("return items.reduce((a, b) => a + b, 0);", ctx: ctx) == "6")
    }

    @Test("a Code-node body with const and an object literal")
    func objectLiteral() throws {
        let program = JSRuntime.source + "\n"
            + (try ExpressionCompiler.compileCode(#"const out = { total: 5, label: "x" }; return out;"#)) + "\n"
            + "print(run([:]).member(\"total\").toStringJS())\n"
        #expect(try runSwift(program).trimmingCharacters(in: .whitespacesAndNewlines) == "5")
    }

    @Test("Object.keys global")
    func objectKeys() throws {
        let program = JSRuntime.source + "\n"
            + (try ExpressionCompiler.compileFunction("={{ Object.keys($json) }}")) + "\n"
            + "print(evaluate([\"$json\": .object([\"a\": .number(1), \"b\": .number(2)])]).toStringJS())\n"
        #expect(try runSwift(program).trimmingCharacters(in: .whitespacesAndNewlines) == "a,b")
    }

    @Test("console.log maps to print")
    func consoleLog() throws {
        let program = JSRuntime.source + "\n"
            + (try ExpressionCompiler.compileCode(#"console.log("hello"); return 1;"#)) + "\n"
            + "print(run([:]).toStringJS())\n"
        let lines = try runSwift(program).split(separator: "\n").map(String.init)
        #expect(lines == ["hello", "1"])
    }

    @Test("await fetch produces an async function and compiles against URLSession")
    func fetchAsync() throws {
        let function = try ExpressionCompiler.compileCode("const r = await fetch($json.url); return r.status;")
        #expect(function.contains("async"))
        #expect(function.contains("JSFetch.fetch"))
        // It must generate valid Swift that links (no JavaScriptCore).
        let program = JSRuntime.source + "\n" + function + "\n"
            + "func _use() async { _ = await run([\"$json\": .object([\"url\": .string(\"https://example.com\")])]) }\n"
        try compileOnly(program)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import Testing
@testable import JSToSwiftKit

@Suite("Transpile to Swift")
struct TranspilerTests {
    private func swift(_ source: String) throws -> String {
        try Transpiler().transpile(source).swift
    }

    @Test("the flagship: add(a, b) becomes native Swift")
    func add() throws {
        let output = try swift("export function add(a: number, b: number): number { return a + b; }")
        #expect(output.contains("public func add(_ a: Double, _ b: Double) -> Double { a + b }"))
        // No JavaScript runtime is referenced.
        #expect(!output.contains("JSValue"))
    }

    @Test("multiplication and implicit return")
    func square() throws {
        let output = try swift("export function square(x: number): number { return x * x; }")
        #expect(output.contains("public func square(_ x: Double) -> Double { x * x }"))
    }

    @Test("string concatenation maps to Swift +")
    func greet() throws {
        let output = try swift("export function greet(name: string): string { return \"Hi \" + name; }")
        #expect(output.contains("public func greet(_ name: String) -> String { \"Hi \" + name }"))
    }

    @Test("JS % on numbers lowers to truncatingRemainder")
    func modulo() throws {
        let output = try swift("export function mod(a: number, b: number): number { return a % b; }")
        #expect(output.contains("a.truncatingRemainder(dividingBy: b)"))
    }

    @Test("if/else lowers to a multi-line body")
    func classify() throws {
        let output = try swift("""
        export function classify(n: number): string {
            if (n > 0) { return "positive"; } else { return "non-positive"; }
        }
        """)
        #expect(output.contains("public func classify(_ n: Double) -> String {"))
        #expect(output.contains("if n > 0 {"))
        #expect(output.contains("return \"positive\""))
        #expect(output.contains("} else {"))
    }

    @Test("JSDoc becomes a Swift doc comment; non-exported stays internal")
    func docsAndVisibility() throws {
        let output = try swift("""
        /** Adds two numbers. */
        function helper(a: number, b: number): number { return a + b; }
        """)
        #expect(output.contains("/// Adds two numbers."))
        #expect(output.contains("func helper("))
        #expect(!output.contains("public func helper("))
    }

    @Test("untyped parameters fall back to the JSValue runtime, not a wrong type")
    func dynamicFallback() throws {
        let output = try Transpiler().transpile("export function passthrough(x): void { return; }")
        #expect(output.swift.contains("x: JSValue"))
        #expect(output.usesRuntime) // a JSValue in the signature needs the runtime shipped
    }

    @Test("string-literal union becomes a raw-value enum")
    func literalUnionEnum() throws {
        let output = try swift("export type Role = \"user\" | \"assistant\" | \"tool\";")
        #expect(output.contains("public enum Role: String, Codable, Sendable {"))
        #expect(output.contains("case user"))
        #expect(output.contains("case assistant"))
    }

    @Test("non-identifier literal keeps a raw value")
    func literalUnionRawValue() throws {
        let output = try swift("export type Kind = \"tool-call\" | \"text\";")
        #expect(output.contains("case toolCall = \"tool-call\""))
        #expect(output.contains("case text"))
    }

    @Test("mixed union becomes an associated-value enum")
    func generalUnionEnum() throws {
        let output = try swift("export type Id = string | number;")
        #expect(output.contains("public enum Id: Sendable {"))
        #expect(output.contains("case string(String)"))
        #expect(output.contains("case number(Double)"))
    }

    @Test("a property-only interface becomes a Codable struct with a public init")
    func interfaceStruct() throws {
        let output = try swift("export interface Point { x: number; y: number; label?: string; }")
        #expect(output.contains("public struct Point: Codable, Sendable {"))
        #expect(output.contains("public var x: Double"))
        #expect(output.contains("public var label: String?"))
        #expect(output.contains("public init(x: Double, y: Double, label: String? = nil) {"))
    }

    @Test("an interface with a Promise method becomes a protocol with async throws")
    func interfaceProtocol() throws {
        let output = try swift("export interface Tool { name: string; execute(args: Args): Promise<Result>; }")
        #expect(output.contains("public protocol Tool: Sendable {"))
        #expect(output.contains("var name: String { get }"))
        #expect(output.contains("func execute(_ args: Args) async throws -> Result"))
    }
}

@Suite("Generated Swift compiles and runs", .serialized)
struct GeneratedSwiftExecutionTests {
    /// Transpiles, appends a `main`, compiles with swiftc, runs, returns stdout.
    private func compileAndRun(_ source: String, main: String, imports: [String] = []) throws -> String {
        let header = imports.map { "import \($0)" }.joined(separator: "\n")
        let swift = header + "\n" + (try Transpiler().transpile(source).swift) + "\n" + main + "\n"
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jstoswift-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("main.swift")
        let binaryURL = directory.appendingPathComponent("program")
        try swift.write(to: sourceURL, atomically: true, encoding: .utf8)

        try run("/usr/bin/xcrun", ["swiftc", sourceURL.path, "-o", binaryURL.path])
        return try run(binaryURL.path, [])
    }

    @discardableResult
    private func run(_ launchPath: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            throw CompilerError.sema("subprocess failed (\(process.terminationStatus)): \(text)")
        }
        return text
    }

    @Test("add runs and returns the sum")
    func addRuns() throws {
        let output = try compileAndRun(
            "export function add(a: number, b: number): number { return a + b; }",
            main: "print(add(2, 3))")
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "5.0")
    }

    @Test("a branching function runs both paths")
    func classifyRuns() throws {
        let output = try compileAndRun("""
        export function classify(n: number): string {
            if (n > 0) { return "positive"; } else { return "non-positive"; }
        }
        """, main: "print(classify(5)); print(classify(-2))")
        let lines = output.split(separator: "\n").map(String.init)
        #expect(lines == ["positive", "non-positive"])
    }

    @Test("a recovered struct and enum decode from JSON")
    func codableRuns() throws {
        let output = try compileAndRun("""
        export type Role = "user" | "assistant";
        export interface Message { role: Role; text: string; }
        """, main: """
        let json = Data(#"{"role":"assistant","text":"hi"}"#.utf8)
        let message = try! JSONDecoder().decode(Message.self, from: json)
        print(message.role.rawValue, message.text)
        """, imports: ["Foundation"])
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "assistant hi")
    }

    @Test("native Swift implements a translated protocol")
    func protocolRuns() throws {
        let output = try compileAndRun("""
        export interface Greeter { greet(name: string): string; }
        """, main: """
        struct Hello: Greeter { func greet(_ name: String) -> String { "Hi \\(name)" } }
        print(Hello().greet("Ada"))
        """)
        #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == "Hi Ada")
    }
}

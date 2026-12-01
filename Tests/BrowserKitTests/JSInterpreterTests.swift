// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Stage 2: the browser JS interpreter runs a useful subset of real JavaScript —
/// loops, assignment/`++`, closures over mutable state, `this`, classes,
/// try/catch, array mutation — against reference-semantic values. No DOM yet.
final class JSInterpreterTests: XCTestCase {
    /// Runs `source` and returns the global `result` binding as a Double.
    private func number(_ source: String) async throws -> Double {
        let interpreter = JSInterpreter()
        try await interpreter.run(source: source)
        guard case let .number(value) = interpreter.lookup("result") else {
            XCTFail("result was \(interpreter.lookup("result")); diagnostics: \(interpreter.diagnostics)")
            return .nan
        }
        return value
    }

    private func string(_ source: String) async throws -> String {
        let interpreter = JSInterpreter()
        try await interpreter.run(source: source)
        guard case let .string(value) = interpreter.lookup("result") else {
            XCTFail("result was \(interpreter.lookup("result")); diagnostics: \(interpreter.diagnostics)")
            return ""
        }
        return value
    }

    private func boolean(_ source: String) async throws -> Bool {
        let interpreter = JSInterpreter()
        try await interpreter.run(source: source)
        guard case let .boolean(value) = interpreter.lookup("result") else {
            XCTFail("result was \(interpreter.lookup("result")); diagnostics: \(interpreter.diagnostics)")
            return false
        }
        return value
    }

    func testArithmeticAndAssignment() async throws {
        var r = try await number("let result = 0; result = 2 + 3 * 4;"); XCTAssertEqual(r, 14)
        r = try await number("let result = 10; result -= 3; result *= 2;"); XCTAssertEqual(r, 14)
        r = try await number("let result = 5; result **= 2;"); XCTAssertEqual(r, 25)
    }

    func testForLoopSum() async throws {
        let r = try await number("let result = 0; for (let i = 1; i <= 100; i++) { result += i; }")
        XCTAssertEqual(r, 5050)
    }

    func testWhileAndBreakContinue() async throws {
        let source = """
        let result = 0; let i = 0;
        while (true) {
            i++;
            if (i > 10) { break; }
            if (i % 2 === 0) { continue; }
            result += i;
        }
        """
        let r = try await number(source)
        XCTAssertEqual(r, 25) // 1+3+5+7+9
    }

    func testForOfOverArray() async throws {
        let r = try await number("let result = 0; for (const x of [10, 20, 30]) { result += x; }")
        XCTAssertEqual(r, 60)
    }

    func testForInOverObject() async throws {
        let r = try await number("const o = { a: 1, b: 2, c: 3 }; let result = 0; for (const k in o) { result += o[k]; }")
        XCTAssertEqual(r, 6)
    }

    func testClosureCapturesMutableState() async throws {
        let source = """
        function counter() {
            let n = 0;
            return function () { n++; return n; };
        }
        const c = counter();
        c(); c();
        const result = c();
        """
        let r = try await number(source)
        XCTAssertEqual(r, 3)
    }

    func testRecursionAndArrowFunctions() async throws {
        let source = """
        const fact = (n) => n <= 1 ? 1 : n * fact(n - 1);
        const result = fact(6);
        """
        let r = try await number(source)
        XCTAssertEqual(r, 720)
    }

    func testArrayMutationIsShared() async throws {
        let source = """
        const a = [1, 2, 3];
        const b = a;
        b.push(4);
        a[0] = 9;
        const result = a.length * 100 + a[0] + b[3];
        """
        let r = try await number(source)
        XCTAssertEqual(r, 413) // length 4 → 400, a[0] 9, b[3] 4
    }

    func testArrayHigherOrderMethods() async throws {
        let source = """
        const result = [1, 2, 3, 4, 5]
            .filter(n => n % 2 === 1)
            .map(n => n * n)
            .reduce((a, b) => a + b, 0);
        """
        let r = try await number(source)
        XCTAssertEqual(r, 35) // 1 + 9 + 25
    }

    func testClassWithFieldsMethodsAndThis() async throws {
        let source = """
        class Counter {
            count = 0;
            constructor(start) { this.count = start; }
            increment() { this.count++; return this; }
            get() { return this.count; }
        }
        const c = new Counter(5);
        c.increment().increment();
        const result = c.get();
        """
        let r = try await number(source)
        XCTAssertEqual(r, 7)
    }

    func testStaticClassMethod() async throws {
        let source = """
        class MathHelp {
            static double(n) { return n * 2; }
        }
        const result = MathHelp.double(21);
        """
        let r = try await number(source)
        XCTAssertEqual(r, 42)
    }

    func testTryCatchFinally() async throws {
        let source = """
        let result = 0;
        try {
            throw new Error("boom");
        } catch (e) {
            result = 1;
        } finally {
            result += 10;
        }
        """
        let r = try await number(source)
        XCTAssertEqual(r, 11)
    }

    func testSwitchWithFallthroughAndDefault() async throws {
        let source = """
        function classify(n) {
            switch (n) {
                case 1: return "one";
                case 2: return "two";
                default: return "many";
            }
        }
        const result = classify(2) + "/" + classify(9);
        """
        let r = try await string(source)
        XCTAssertEqual(r, "two/many")
    }

    func testStringAndTemplateOperations() async throws {
        let source = """
        const name = "ada";
        const result = `Hi ${name.toUpperCase()}, ${[1,2,3].join("-")}`;
        """
        let r = try await string(source)
        XCTAssertEqual(r, "Hi ADA, 1-2-3")
    }

    func testObjectSpreadAndStringify() async throws {
        let source = """
        const base = { a: 1, b: 2 };
        const merged = { ...base, c: 3 };
        const result = JSON.stringify(merged);
        """
        let r = try await string(source)
        XCTAssertEqual(r, #"{"a":1,"b":2,"c":3}"#)
    }

    func testTypeof() async throws {
        var r = try await string("const result = typeof 5;"); XCTAssertEqual(r, "number")
        r = try await string("const result = typeof undefinedGlobalThing;"); XCTAssertEqual(r, "undefined")
    }

    func testEqualityCoercions() async throws {
        let r = try await boolean("const result = (1 == '1') && (null == undefined) && (1 !== '1');")
        XCTAssertTrue(r)
    }

    func testAwaitOnResolvedPromise() async throws {
        let source = """
        async function go() { return await Promise.resolve(41) + 1; }
        let result = 0;
        result = await go();
        """
        let r = try await number(source)
        XCTAssertEqual(r, 42)
    }

    func testUnsupportedGracefulDiagnostic() async throws {
        // An uncaught top-level throw records a diagnostic and never crashes.
        let interpreter = JSInterpreter()
        try await interpreter.run(source: "throw new Error('unhandled at top level');")
        XCTAssertFalse(interpreter.diagnostics.isEmpty)
    }
}

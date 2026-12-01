// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `eval(code)` parses and runs source for its completion value, in the global
/// scope. The indirect form `(0, eval)("this")` is a common way libraries grab
/// globalThis (doT does it); it must return the global object.
final class JSEvalTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testEvalCompletionValue() async throws {
        let r = await value("eval('1 + 2 * 3')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "7", r.html)
    }

    func testEvalLastExpressionAfterStatements() async throws {
        let r = await value("eval('var q = 10; q * q')")
        XCTAssertEqual(v(r.html), "100", r.html)
    }

    func testIndirectEvalReturnsGlobalObject() async throws {
        let r = await value("(function(){ var g = (0, eval)('this'); return (g === window) + ':' + (typeof g.document); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true:object", r.html)
    }

    func testEvalNonStringReturnedUnchanged() async throws {
        let r = await value("eval(42)")
        XCTAssertEqual(v(r.html), "42", r.html)
    }
}

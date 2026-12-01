// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Two modern-JS forms minified bundles depend on (both surfaced by Alpine.js):
/// destructuring parameters on function declarations, and an arrow function used
/// as a ternary branch. These assert the runtime behaviour, not just the parse.
final class JSModernParamTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testDestructuringObjectParameterBinds() async throws {
        let r = await value("(function(){ function greet({ name, greeting = 'Hi' }) { return greeting + ', ' + name; } return greet({ name: 'Sam' }); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "Hi, Sam", r.html)
    }

    func testDestructuringArrayParameterBinds() async throws {
        let r = await value("(function(){ function first([a, b]) { return a + '-' + b; } return first([10, 20]); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "10-20", r.html)
    }

    func testArrowAsTernaryConsequent() async throws {
        let r = await value("(function(t){ var r = typeof t != 'function' ? () => t : t; return r(); })('X')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "X", r.html)
    }

    func testArrowAsTernaryConsequentIsCalled() async throws {
        let r = await value("(function(){ var f = true ? () => 5 : 6; return f(); })()")
        XCTAssertEqual(v(r.html), "5", r.html)
    }
}

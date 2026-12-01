// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `new Function(argNames…, body)` / `Function(…)` builds a function from source,
/// parsed by the shared front end and run under the same bounded interpreter.
/// Template engines (doT, lodash.template) compile their templates this way.
final class JSFunctionConstructorTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testNewFunctionWithParams() async throws {
        let r = await value("(new Function('a', 'b', 'return a + b;'))(2, 3)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "5", r.html)
    }

    func testFunctionCalledWithoutNew() async throws {
        let r = await value("(Function('x', 'return x * x;'))(5)")
        XCTAssertEqual(v(r.html), "25", r.html)
    }

    func testFunctionCompilesATemplateBody() async throws {
        // The template-engine shape: a compiled loop that builds an HTML string.
        let r = await value("(function(){ var f = new Function('items', 'var s=\"\"; for (var i=0;i<items.length;i++){ s+=\"<li>\"+items[i]+\"</li>\"; } return s;'); return f(['a','b']); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "<li>a</li><li>b</li>", r.html)
    }

    func testConstructorReturningAFunctionIsAdopted() async throws {
        // A user constructor that returns a function yields that function (JS: any
        // object return, functions included, replaces `this`).
        let r = await value("(function(){ function F(){ return function(){ return 'inner'; }; } return new F()(); })()")
        XCTAssertEqual(v(r.html), "inner", r.html)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `new` with a non-identifier callee: `new this.Ctor()` and `new registry[name]()`.
/// OOP and module code (Handlebars: `new this.compiler`) rely on these.
final class JSNewCalleeTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testNewThisMember() async throws {
        let r = await value("(function(){ function Inner(){ this.v = 7; } var host = { Inner: Inner, make: function(){ return new this.Inner(); } }; return host.make().v; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "7", r.html)
    }

    func testNewIndexCallee() async throws {
        let r = await value("(function(){ function A(){ this.k = 'a'; } var reg = { widget: A }; var n = 'widget'; return new reg[n]().k; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "a", r.html)
    }

    func testNewParenthesizedCallee() async throws {
        // `new (a || b)()` — the constructor is a parenthesized expression (lodash).
        let r = await value("(function(){ function A(){ this.t = 'A'; } var a = null, b = A; return new (a || b)().t; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "A", r.html)
    }
}

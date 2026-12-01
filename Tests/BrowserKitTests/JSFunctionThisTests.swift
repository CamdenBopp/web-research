// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A `function(){}` expression gets dynamic `this` (bound by the call), while `=>`
/// stays lexical. Previously function expressions were lowered to arrows and
/// wrongly lexicalized `this`, so o.foo = function(){ this.x } saw undefined.
final class JSFunctionThisTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testFunctionExpressionMethodCallBindsThis() async throws {
        let r = await value("(function(){ var o = {x: 42}; o.foo = function(){ return this.x; }; return o.foo(); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "42", r.html)
    }

    func testArrowStaysLexical() async throws {
        // An arrow inside a method sees the method's `this`, not its own.
        let r = await value("(function(){ var o = {x: 7, run(){ return [1].map(() => this.x)[0]; }}; return o.run(); })()")
        XCTAssertEqual(v(r.html), "7", r.html)
    }


    func testCustomIteratorWithFunctionExpressionThis() async throws {
        // The pattern that first surfaced the bug now works.
        let r = await value("""
            (function () {
                var obj = { items: [5, 6, 7] };
                obj[Symbol.iterator] = function () {
                    var i = 0, self = this;
                    return { next: function () { return i < self.items.length ? { value: self.items[i++], done: false } : { done: true }; } };
                };
                return [...obj].join(',');
            })()
        """)
        XCTAssertEqual(v(r.html), "5,6,7", r.html)
    }
}

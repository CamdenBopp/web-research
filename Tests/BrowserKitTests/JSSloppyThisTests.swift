// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A non-arrow function called with no receiver sees the global object as `this`
/// (sloppy mode), not undefined — the classic globalThis idioms
/// `(function(){ return this })()` and `Function("return this")()`, pervasive in
/// UMD headers and polyfills. Method calls still bind `this` to the receiver.
final class JSSloppyThisTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testBareCallThisIsGlobal() async throws {
        let r = await value("(function(){ return this === window; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true", r.html)
    }

    func testFunctionConstructorReturnThis() async throws {
        let r = await value("(new Function('return this'))().Promise === Promise")
        XCTAssertEqual(v(r.html), "true", r.html)
    }

    func testMethodThisStillReceiver() async throws {
        let r = await value("(function(){ var o = { v: 9, m: function(){ return this.v; } }; return o.m(); })()")
        XCTAssertEqual(v(r.html), "9", r.html)
    }

    func testCallWithNullThisIsGlobal() async throws {
        let r = await value("(function(){ return (function(){ return this === window; }).call(null); })()")
        XCTAssertEqual(v(r.html), "true", r.html)
    }
}

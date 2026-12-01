// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Private class members (`#field`, `#method()`) — an ES2022 feature that
/// ESNext-targeted bundles emit. The `#name` lexes as an identifier "#name", so
/// it declares and reads as an ordinary named member (private only by spelling,
/// which is all the extraction tier needs).
final class JSPrivateFieldTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testPrivateFieldReadThroughMethod() async throws {
        let r = await value("(function(){ class A { #x = 42; getX() { return this.#x; } } return new A().getX(); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "42", r.html)
    }

    func testPrivateMethodMutatesPrivateField() async throws {
        let r = await value("(function(){ class C { #n = 1; #inc() { this.#n++; return this.#n; } bump() { return this.#inc(); } } var c = new C(); return c.bump() + ',' + c.bump(); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2,3", r.html)
    }
}

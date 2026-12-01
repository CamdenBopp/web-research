// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Computed class member names — `[k]() {}`, `[expr] = v`, `[Symbol.iterator]() {}`.
/// Modern class code uses these; the key expression is evaluated at class definition.
final class JSComputedClassMemberTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testComputedMethodName() async throws {
        let r = await value("(function(){ var k = 'go'; class C { [k](){ return 'went'; } } return new C().go(); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "went", r.html)
    }

    func testComputedFieldName() async throws {
        let r = await value("(function(){ var K = 'v'; class C { [K] = 42; } return new C().v; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "42", r.html)
    }

    func testComputedKeyExpression() async throws {
        let r = await value("(function(){ class C { ['a' + 'b'](){ return 'AB'; } } return new C().ab(); })()")
        XCTAssertEqual(v(r.html), "AB", r.html)
    }

    func testSymbolIteratorMethodKeyRoundTrips() async throws {
        let r = await value("(function(){ class C { [Symbol.iterator](){ return 'iter'; } } var c = new C(); return c[Symbol.iterator](); })()")
        XCTAssertEqual(v(r.html), "iter", r.html)
    }
}

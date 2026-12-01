// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The optional thisArg to forEach/map/filter/some/every/find sets the callback's
/// `this` (now meaningful since function expressions bind dynamic `this`).
final class JSCallbackThisArgTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testForEachThisArg() async throws {
        let r = await value("(function(){ var acc = {sum: 0}; [1,2,3].forEach(function(n){ this.sum += n; }, acc); return acc.sum; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "6", r.html)
    }

    func testMapThisArg() async throws {
        let r = await value("(function(){ var ctx = {factor: 10}; return [1,2,3].map(function(n){ return n * this.factor; }, ctx).join(','); })()")
        XCTAssertEqual(v(r.html), "10,20,30", r.html)
    }

    func testFilterThisArg() async throws {
        let r = await value("(function(){ var ctx = {min: 2}; return [1,2,3,4].filter(function(n){ return n >= this.min; }, ctx).join(','); })()")
        XCTAssertEqual(v(r.html), "2,3,4", r.html)
    }
}

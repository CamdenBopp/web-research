// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `typeof Symbol()` is "symbol" (the tier models a symbol as a tagged object),
/// so `typeof x === 'symbol'` guards behave; plain objects stay "object".
final class JSTypeofSymbolTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testTypeofSymbolIsSymbol() async throws {
        let r = await value("typeof Symbol('d')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "symbol", r.html)
    }

    func testTypeofPlainObjectStaysObject() async throws {
        let r = await value("typeof {} + ':' + typeof []")
        XCTAssertEqual(v(r.html), "object:object", r.html)
    }
}

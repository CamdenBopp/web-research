// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Array.prototype.includes` uses SameValueZero, so it finds NaN — unlike
/// `indexOf`, which uses `===` and never matches NaN.
final class JSArrayIncludesNaNTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testIncludesFindsNaN() async throws {
        let r = await value("[1, NaN, 3].includes(NaN)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true", r.html)
    }

    func testIndexOfDoesNotFindNaN() async throws {
        let r = await value("[1, NaN, 3].indexOf(NaN)")
        XCTAssertEqual(v(r.html), "-1", r.html) // indexOf uses ===, so NaN is never found
    }

    func testIncludesNormalValuesUnaffected() async throws {
        let r = await value("[1, 2, 3].includes(2) + ':' + [1, 2, 3].includes(9)")
        XCTAssertEqual(v(r.html), "true:false", r.html)
    }
}

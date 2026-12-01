// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Math.round uses JS half-toward-+Infinity semantics, and Number.toLocaleString
/// honors currency/percent style and fraction-digit options (prices/percentages
/// appear in rendered content).
final class JSNumberFormatRoundTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testMathRoundHalfTowardPositiveInfinity() async throws {
        let r = await value("Math.round(2.5) + ',' + Math.round(-2.5) + ',' + Math.round(-2.6) + ',' + Math.round(2.4)")
        XCTAssertEqual(v(r.html), "3,-2,-3,2", r.html)
    }

    func testToLocaleStringCurrency() async throws {
        let r = await value("(5).toLocaleString('en-US', {style:'currency', currency:'USD'})")
        XCTAssertEqual(v(r.html), "$5.00", r.html)
    }

    func testToLocaleStringPercent() async throws {
        let r = await value("(0.5).toLocaleString('en-US', {style:'percent'})")
        XCTAssertTrue(v(r.html).contains("50"), v(r.html))
    }

    func testToLocaleStringPlainStillWorks() async throws {
        let r = await value("(1234567).toLocaleString('en-US')")
        XCTAssertEqual(v(r.html), "1,234,567", r.html)
    }

    func testToLocaleStringFractionDigits() async throws {
        let r = await value("(3.14159).toLocaleString('en-US', {minimumFractionDigits: 2, maximumFractionDigits: 2})")
        XCTAssertEqual(v(r.html), "3.14", r.html)
    }
}

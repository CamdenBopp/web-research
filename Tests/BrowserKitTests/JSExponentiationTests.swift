// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `**` is right-associative (`2 ** 3 ** 2 === 512`), unlike the left-associative
/// arithmetic operators. This verifies the runtime result, not just the parse.
final class JSExponentiationTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testRightAssociative() async throws {
        let r = await value("2 ** 3 ** 2")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "512", r.html) // 2 ** (3 ** 2) = 2 ** 9
    }

    func testParensOverrideToLeft() async throws {
        let r = await value("(2 ** 3) ** 2")
        XCTAssertEqual(v(r.html), "64", r.html)
    }

    func testDivisionStaysLeftAssociative() async throws {
        let r = await value("16 / 2 / 2")
        XCTAssertEqual(v(r.html), "4", r.html)
    }
}

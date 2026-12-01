// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Date.UTC(y, m, d, …)` — the common way to build a timezone-stable timestamp.
/// It was missing, so `new Date(Date.UTC(…))` and everything downstream
/// (toISOString, getTime, date arithmetic) errored.
final class JSDateUTCTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testUTCTimestamp() async throws {
        let r = await value("Date.UTC(2020, 0, 1)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1577836800000", r.html)
    }

    func testRoundTripsThroughToISOString() async throws {
        let r = await value("new Date(Date.UTC(2020, 0, 15, 10, 30, 0)).toISOString()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2020-01-15T10:30:00.000Z", r.html)
    }

    func testDateArithmeticInDays() async throws {
        let r = await value("(function(){ var a = new Date(Date.UTC(2020, 0, 2)), b = new Date(Date.UTC(2020, 0, 1)); return (a - b) / 86400000; })()")
        XCTAssertEqual(v(r.html), "1", r.html)
    }
}

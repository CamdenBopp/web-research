// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `new Date(year, monthIndex, day, …)` — the component constructor. Previously
/// only the no-arg, timestamp, and string forms worked; multiple args fell
/// through to `Date(firstNumber)`, so `new Date(2020, 0, 15)` was epoch+2020ms.
/// Computed in UTC, matching the getUTC*/get* readers.
final class JSDateConstructorTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testYearMonthDay() async throws {
        let r = await value("(function(){ var d = new Date(2020, 0, 15); return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate(); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2020-1-15", r.html)
    }

    func testHoursMinutes() async throws {
        let r = await value("(function(){ var d = new Date(2023, 5, 1, 14, 30); return d.getHours() + ':' + d.getMinutes(); })()")
        XCTAssertEqual(v(r.html), "14:30", r.html)
    }

    func testTimestampFormStillWorks() async throws {
        let r = await value("new Date(0).getFullYear()")
        XCTAssertEqual(v(r.html), "1970", r.html)
    }

    func testStringFormStillWorks() async throws {
        let r = await value("new Date('2019-03-15T00:00:00Z').getFullYear()")
        XCTAssertEqual(v(r.html), "2019", r.html)
    }
}

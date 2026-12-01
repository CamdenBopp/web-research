// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A last round of standard built-ins: Array.copyWithin, String.fromCodePoint,
/// Object.groupBy, and Intl.RelativeTimeFormat ("N days ago" content).
final class JSMoreBuiltins2Tests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testCopyWithin() async throws {
        let r = await value("[1,2,3,4,5].copyWithin(0,3).join(',')")
        XCTAssertEqual(v(r.html), "4,5,3,4,5", r.html)
    }

    func testFromCodePoint() async throws {
        let r = await value("String.fromCodePoint(72, 105)")
        XCTAssertEqual(v(r.html), "Hi", r.html)
    }

    func testObjectGroupBy() async throws {
        let r = await value("""
            (function () {
                var g = Object.groupBy([1,2,3,4,5], function(n){ return n % 2 ? 'odd' : 'even'; });
                return g.odd.join(',') + '|' + g.even.join(',');
            })()
        """)
        XCTAssertTrue(v(r.html) == "1,3,5|2,4", r.html)
    }

    func testRelativeTimeFormat() async throws {
        let r = await value("""
            (function () {
                var rtf = new Intl.RelativeTimeFormat('en');
                return rtf.format(-1, 'day') + '|' + rtf.format(3, 'hour') + '|' + rtf.format(-2, 'week');
            })()
        """)
        XCTAssertEqual(v(r.html), "1 day ago|in 3 hours|2 weeks ago", r.html)
    }
}

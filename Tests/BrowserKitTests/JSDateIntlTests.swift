// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Date getter completeness and a minimal Intl (NumberFormat/DateTimeFormat) —
/// the formatting a first-party script does for bylines, timestamps, and counts,
/// which would otherwise abort the render at the first missing method.
final class JSDateIntlTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testDateGetters() async throws {
        let html = """
        <html><body>
        <script>
            const d = new Date('2026-01-15T10:30:45Z');
            document.body.setAttribute('data-year', String(d.getUTCFullYear()));
            document.body.setAttribute('data-month', String(d.getMonth()));
            document.body.setAttribute('data-ms', String(d.getMilliseconds()));
            document.body.setAttribute('data-tz', String(d.getTimezoneOffset()));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-year="2026""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-month="0""#))   // January is 0
        XCTAssertTrue(result.html.contains(#"data-ms="0""#))
        XCTAssertTrue(result.html.contains(#"data-tz="0""#))
    }

    func testIntlNumberAndDateFormat() async throws {
        let html = """
        <html><body>
        <script>
            const currency = new Intl.NumberFormat('en-US', { style: 'currency', currency: 'USD' }).format(1234.5);
            const grouped = new Intl.NumberFormat('en-US').format(1234567);
            const dateOK = new Intl.DateTimeFormat('en-US').format(new Date('2026-01-15T00:00:00Z')).length > 0;
            document.body.setAttribute('data-cur', currency);
            document.body.setAttribute('data-num', grouped);
            document.body.setAttribute('data-date', String(dateOK));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-cur="$1,234.5"#), "currency: \(result.html)")
        XCTAssertTrue(result.html.contains(#"data-num="1,234,567""#))
        XCTAssertTrue(result.html.contains(#"data-date="true""#))
    }
}

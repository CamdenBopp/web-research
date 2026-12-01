// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// new Date(string) / Date.parse handle common byline and feed date formats
/// (they used to yield NaN outside ISO / yyyy-MM-dd).
final class JSDateParseTests: XCTestCase {
    func testCommonDateFormats() async throws {
        let html = """
        <html><body><script>
            function y(s) { const d = new Date(s); return isNaN(d.getTime()) ? 'NaN' : String(d.getUTCFullYear()) + '-' + (d.getUTCMonth()+1); }
            document.body.setAttribute('data-a', y('January 15, 2026'));
            document.body.setAttribute('data-b', y('Jan 15, 2026'));
            document.body.setAttribute('data-c', y('2026/03/09'));
            document.body.setAttribute('data-d', y('03/09/2026'));
            document.body.setAttribute('data-e', y('2026-01-15T10:30:00Z'));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://e.com/")!, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-a="2026-1""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-b="2026-1""#))
        XCTAssertTrue(result.html.contains(#"data-c="2026-3""#))
        XCTAssertTrue(result.html.contains(#"data-d="2026-3""#))
        XCTAssertTrue(result.html.contains(#"data-e="2026-1""#))
    }
}

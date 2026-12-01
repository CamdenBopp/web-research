// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Number formatting and String.split edge cases: toFixed/toPrecision/toString
/// must not trap on non-finite args, and split must honor its limit.
final class JSNumberSplitTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body>\(bodyMarker)<script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }
    private let bodyMarker = "<article><p>Body content long enough to survive extraction regardless of what a sibling number-formatting script does.</p></article>"

    func testToFixedAndFriends() async throws {
        let result = await render("""
            document.body.setAttribute('data-fixed', (3.14159).toFixed(2));
            document.body.setAttribute('data-hex', (255).toString(16));
            document.body.setAttribute('data-prec', (123.456).toPrecision(4));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-fixed="3.14""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-hex="ff""#))
        XCTAssertTrue(result.html.contains(#"data-prec="123.5""#))
    }

    func testNumberFormattingDoesNotTrapOnInfinity() async throws {
        // Int(Double.infinity) traps — these must not crash.
        let result = await render("""
            try { (1).toFixed(Infinity); } catch (e) {}
            try { (1).toString(Infinity); } catch (e) {}
            try { (1).toPrecision(1e309); } catch (e) {}
        """)
        XCTAssertTrue(result.html.contains("Body content long enough"), result.html)
    }

    func testNumberToLocaleString() async throws {
        let result = await render("""
            document.body.setAttribute('data-n', (1234567).toLocaleString());
            document.body.setAttribute('data-f', (1234.5).toLocaleString());
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-n="1,234,567""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-f="1,234.5""#))
    }

    func testSplitLimit() async throws {
        let result = await render("""
            document.body.setAttribute('data-a', 'a,b,c,d'.split(',', 2).join('|'));
            document.body.setAttribute('data-b', 'a,b,c,d'.split(',').length + '');
            document.body.setAttribute('data-c', 'a1b2c3'.split(/\\d/, 2).join('|'));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-a="a|b""#), result.html)  // limited to 2
        XCTAssertTrue(result.html.contains(#"data-b="4""#))                 // no limit
        XCTAssertTrue(result.html.contains(#"data-c="a|b""#))               // regex split, limit 2
    }
}

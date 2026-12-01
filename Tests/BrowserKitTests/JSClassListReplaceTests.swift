// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// classList.replace(old, new) swaps one token for another in place — a common
/// state-transition idiom (replace('collapsed','expanded')). It was missing, so
/// any render that called it threw and aborted that code path.
final class JSClassListReplaceTests: XCTestCase {
    private func render(_ script: String, initialClass: String) async -> JSRenderResult {
        let html = """
        <html><body><div id="el" class="\(initialClass)"></div>
        <script>var el = document.getElementById('el'); \(script)</script>
        </body></html>
        """
        return await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
    }

    func testReplacePreservesPositionAndOtherClasses() async throws {
        let result = await render("el.classList.replace('collapsed', 'expanded');",
                                  initialClass: "card collapsed shadow")
        XCTAssertTrue(result.html.contains("class=\"card expanded shadow\""), result.html)
    }

    func testReplaceReturnsTrueWhenPresent() async throws {
        let result = await render("""
            var ok = el.classList.replace('a', 'b');
            el.setAttribute('data-ok', String(ok));
        """, initialClass: "a")
        XCTAssertTrue(result.html.contains("data-ok=\"true\""), result.html)
        XCTAssertTrue(result.html.contains("class=\"b\""), result.html)
    }

    func testReplaceMissingTokenIsNoOpReturningFalse() async throws {
        let result = await render("""
            var ok = el.classList.replace('nope', 'z');
            el.setAttribute('data-ok', String(ok));
        """, initialClass: "one two")
        XCTAssertTrue(result.html.contains("data-ok=\"false\""), result.html)
        XCTAssertTrue(result.html.contains("class=\"one two\""), result.html)
        XCTAssertFalse(result.html.contains("class=\"one two z\""), result.html)
    }

    func testReplaceDedupesWhenTargetAlreadyPresent() async throws {
        // ['a','b'].replace('a','b') → ['b'], not ['b','b'].
        let result = await render("el.classList.replace('a', 'b');", initialClass: "a b")
        XCTAssertTrue(result.html.contains("class=\"b\""), result.html)
        XCTAssertFalse(result.html.contains("class=\"b b\""), result.html)
    }
}

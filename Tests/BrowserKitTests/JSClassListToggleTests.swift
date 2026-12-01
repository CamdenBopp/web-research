// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// classList.toggle(name, force) must honor the force argument: toggle(name, true)
/// always adds, toggle(name, false) always removes, and it returns the resulting
/// membership. el.classList.toggle('active', condition) is a staple of first-party
/// update code; ignoring force made repeated calls flip-flop the class.
final class JSClassListToggleTests: XCTestCase {
    private func render(_ script: String, initialClass: String = "") async -> JSRenderResult {
        let html = """
        <html><body><div id="el" class="\(initialClass)"></div>
        <script>var el = document.getElementById('el'); \(script)</script>
        </body></html>
        """
        return await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
    }

    func testForceTrueIsIdempotent() async throws {
        // Two forced-on calls must leave exactly one "open" class, not flip it off.
        let result = await render("el.classList.toggle('open', true); el.classList.toggle('open', true);")
        XCTAssertTrue(result.html.contains("class=\"open\""), result.html)
    }

    func testForceFalseRemovesAndStaysOff() async throws {
        let result = await render("el.classList.toggle('active', false); el.classList.toggle('active', false);",
                                  initialClass: "active")
        // Check the attribute itself, not the whole document (the <script> text
        // also contains the word "active").
        XCTAssertFalse(result.html.contains("class=\"active\""), result.html)
        XCTAssertTrue(result.html.contains("class=\"\""), result.html)
    }

    func testForceReturnValueReflectsState() async throws {
        let result = await render("""
            var a = el.classList.toggle('x', true);
            var b = el.classList.toggle('y', false);
            el.setAttribute('data-a', String(a));
            el.setAttribute('data-b', String(b));
        """)
        XCTAssertTrue(result.html.contains("data-a=\"true\""), result.html)
        XCTAssertTrue(result.html.contains("data-b=\"false\""), result.html)
    }

    func testNoForceStillFlips() async throws {
        // Without the second argument the classic flip behavior is preserved.
        let flipped = await render("el.classList.toggle('flag'); el.classList.toggle('flag');")
        XCTAssertFalse(flipped.html.contains("class=\"flag\""), "two flips should cancel:\n\(flipped.html)")
        XCTAssertTrue(flipped.html.contains("class=\"\""), flipped.html)
        let once = await render("el.classList.toggle('flag');")
        XCTAssertTrue(once.html.contains("class=\"flag\""), once.html)
    }
}

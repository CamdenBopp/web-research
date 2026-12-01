// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The CSS attribute operators [attr^=], [attr$=], [attr*=], [attr~=], [attr|=]
/// used to silently match nothing: the parser split on the first "=" and kept the
/// operator glyph as part of the attribute name (e.g. "class*"), so the guard that
/// looks the attribute up always failed. First-party querySelector calls lean on
/// these ([href^="/"], [class*="active"], [data-id$="-x"]).
final class JSAttributeSelectorTests: XCTestCase {
    private func tree() -> DOMNode {
        HTMLParsing.parseDocument("""
        <html><body>
        <a id="a1" href="/local/one" class="nav active" data-key="row-42" lang="en-US">one</a>
        <a id="a2" href="https://ext.example/x" class="nav" data-key="row-7" lang="en">two</a>
        <a id="a3" href="/local/two" class="footer-link" data-key="head-42" lang="fr">three</a>
        </body></html>
        """)
    }

    private func ids(_ selector: String) -> [String] {
        CSSSelector.query(tree(), selector, firstOnly: false).compactMap { $0.attribute("id") }
    }

    func testPrefixOperator() {
        XCTAssertEqual(ids(#"a[href^="/local"]"#), ["a1", "a3"])
    }

    func testSuffixOperator() {
        XCTAssertEqual(ids(#"[data-key$="-42"]"#), ["a1", "a3"])
    }

    func testSubstringOperator() {
        XCTAssertEqual(ids(#"[class*="active"]"#), ["a1"])
        XCTAssertEqual(ids(#"[href*="ext.example"]"#), ["a2"])
    }

    func testWordOperator() {
        // [class~="nav"] matches a whitespace-separated word, not a substring.
        XCTAssertEqual(ids(#"[class~="nav"]"#), ["a1", "a2"])
        XCTAssertEqual(ids(#"[class~="foot"]"#), [], "must not match a partial word")
    }

    func testDashOperator() {
        // [lang|="en"] matches "en" and "en-US" but not "fr".
        XCTAssertEqual(ids(#"[lang|="en"]"#), ["a1", "a2"])
    }

    func testExactAndExistsStillWork() {
        XCTAssertEqual(ids(#"[lang="fr"]"#), ["a3"])
        XCTAssertEqual(ids("[data-key]"), ["a1", "a2", "a3"])
    }

    func testEmptyValueMatchesNothingForSubstringFamily() {
        XCTAssertEqual(ids(#"[class*=""]"#), [], "empty substring value matches nothing per CSS")
        XCTAssertEqual(ids(#"[href^=""]"#), [])
    }

    /// End-to-end: a render script that selects by attribute operator and mutates.
    func testAttributeOperatorDrivesRender() async throws {
        let html = """
        <html><body>
        <div class="card draft">A</div>
        <div class="card published">B</div>
        <div class="card published">C</div>
        <script>
            var live = document.querySelectorAll('[class*="published"]');
            var out = document.createElement('p');
            out.id = 'count';
            out.textContent = 'live: ' + live.length;
            document.body.appendChild(out);
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(result.html.contains("live: 2"), result.html)
    }
}

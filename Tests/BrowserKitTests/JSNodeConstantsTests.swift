// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Node type constants (`Node.ELEMENT_NODE` …) match `node.nodeType`, so
/// `if (n.nodeType === Node.ELEMENT_NODE)` traversal branches correctly.
final class JSNodeConstantsTests: XCTestCase {
    func testNodeTypeTraversal() async throws {
        let html = """
        <html><body><div id="host">text<span>a</span><!--c--><b>bold body content long enough to read</b></div>
        <script>
            const host = document.getElementById('host');
            let elements = 0, texts = 0;
            for (const n of host.childNodes) {
                if (n.nodeType === Node.ELEMENT_NODE) elements++;
                else if (n.nodeType === Node.TEXT_NODE) texts++;
            }
            document.body.setAttribute('data-el', String(elements));
            document.body.setAttribute('data-tx', String(texts));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://e.com/")!, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-el="2""#), result.html)  // span, b
        XCTAssertTrue(result.html.contains(#"data-tx="1""#))               // "text"
    }
}

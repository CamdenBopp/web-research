// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `element.dataset` reads AND writes reflect to data-* attributes (writes used to
/// be silently lost), including camelCase ↔ kebab-case conversion.
final class JSDatasetTests: XCTestCase {
    func testDatasetReadWriteReflectsToAttributes() async throws {
        let html = """
        <html><body><div id="card" data-item-id="42">card</div>
        <script>
            const card = document.getElementById('card');
            const readBack = card.dataset.itemId;         // reads data-item-id
            card.dataset.state = 'open';                   // writes data-state
            card.dataset.userName = 'ada';                 // writes data-user-name (kebab)
            card.textContent = readBack + '/' + card.getAttribute('data-state') + '/' + card.getAttribute('data-user-name');
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://example.com/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("42/open/ada"), result.html)
        // The written attributes are present in the serialized DOM.
        XCTAssertTrue(result.html.contains(#"data-state="open""#))
        XCTAssertTrue(result.html.contains(#"data-user-name="ada""#))
    }
}

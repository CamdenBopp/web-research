// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Array.flat honors its depth argument (was always one level).
final class JSFlatTests: XCTestCase {
    func testFlatDepth() async throws {
        let html = """
        <html><body><script>
            document.body.setAttribute('data-d1', JSON.stringify([1,[2,[3,[4]]]].flat()));
            document.body.setAttribute('data-d2', JSON.stringify([1,[2,[3,[4]]]].flat(2)));
            document.body.setAttribute('data-inf', JSON.stringify([1,[2,[3,[4]]]].flat(Infinity)));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://e.com/")!, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-d1="[1,2,[3,[4]]]""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-d2="[1,2,3,[4]]""#))
        XCTAssertTrue(result.html.contains(#"data-inf="[1,2,3,4]""#))
    }
}

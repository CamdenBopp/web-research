// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// localStorage/sessionStorage support both getItem/setItem and property access
/// (`localStorage.token = 'x'`), which round-trips within a render.
final class JSStorageTests: XCTestCase {
    func testStoragePropertyAndMethodAccess() async throws {
        let html = """
        <html><body><div id="out"></div>
        <script>
            localStorage.setItem('a', '1');
            localStorage.b = '2';                       // property write
            sessionStorage.c = '3';
            const viaGet = localStorage.getItem('b');    // method read of a property write
            const viaProp = localStorage.a;              // property read of a setItem write
            document.getElementById('out').textContent =
                viaGet + '/' + viaProp + '/' + sessionStorage.c + '/' + localStorage.length;
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://example.com/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("2/1/3/2"), result.html)  // b, a, c, and length=2 (a,b)
    }
}

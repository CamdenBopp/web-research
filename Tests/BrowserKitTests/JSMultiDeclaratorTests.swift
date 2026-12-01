// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 7: multi-declarator declarations — `let a = 1, b = 2` in a statement list
/// and `for (let i = 0, n = len; …)` in a for-header. Both used to fail to parse.
final class JSMultiDeclaratorTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testStatementMultiDeclarator() async throws {
        let html = """
        <html><body>
        <script>
            let a = 1, b = 2, c = a + b;
            const { x } = { x: 'X' }, y = 'Y';   // mixed: pattern then simple
            document.body.setAttribute('data-sum', String(c));
            document.body.setAttribute('data-mix', x + y);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-sum="3""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-mix="XY""#))
    }

    func testForHeaderMultiDeclarator() async throws {
        let html = """
        <html><body>
        <script>
            const values = [10, 20, 30, 40];
            let total = 0;
            for (let i = 0, n = values.length; i < n; i++) { total += values[i]; }
            document.body.setAttribute('data-total', String(total));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-total="100""#), "\(result.html)\n\(result.diagnostics)")
    }

    func testMultiDeclaratorBuildsContent() async throws {
        // A realistic bootstrap that leans on multi-declarator to assemble content.
        let html = """
        <html><body><main id=app></main>
        <script>
            const title = 'Multi-declarator render', lead = 'The article body was built ' +
                'by a script that declared several bindings in one statement and looped with a ' +
                'multi-declarator for-header, which is exactly the shape that used to fail to parse.';
            let root = document.getElementById('app'), article = document.createElement('article');
            article.innerHTML = '<h1>' + title + '</h1><p>' + lead + '</p>';
            root.appendChild(article);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Multi-declarator render"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("used to fail to parse"))
    }
}

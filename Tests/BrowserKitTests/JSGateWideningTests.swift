// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The JS tier fires not only on a thin page but on one whose static extraction is
/// over the thin line yet still modest, when scripts add substantial content (an
/// article with a static intro plus a JS-rendered body). Adoption requires the JS
/// render to add meaningfully more, so decent static results aren't regressed.
/// Driven through the real PageReader fetch path.
final class JSGateWideningTests: XCTestCase {
    func testModestStaticPlusJSContentIsRescued() async throws {
        let intro = String(repeating: "This introduction is real prose present in the static HTML and long enough to be extracted as a body over the thin threshold. ", count: 3)
        let jsBody = String(repeating: "This additional section is written into the page by an inline script after load, adding substantially more readable article content. ", count: 5)
        let shell = """
        <html><head><title>Report</title></head><body>
        <article><h1>Quarterly Report</h1><p>\(intro)</p><div id="rest"></div></article>
        <script>
            document.getElementById('rest').innerHTML = '<section><p>\(jsBody)</p></section>';
        </script></body></html>
        """
        let url = URL(string: "https://reports.example/q")!
        let staticDoc = PageReader.extractHTMLDocument(html: shell, url: url)
        XCTAssertFalse(staticDoc.isThin, "precondition: static body is \(staticDoc.body.count) chars (> thin)")

        let reader = PageReader(transport: StubTransport(routes: ["/q": (200, shell)]))
        let (page, _) = try await reader.page(for: url)
        XCTAssertTrue(page.text.contains("written into the page by an inline script"), page.text.prefix(500).description)
        XCTAssertTrue(page.text.contains("+jsdom"), "expected the JS tier to be adopted:\n\(page.text.prefix(400))")
    }
}

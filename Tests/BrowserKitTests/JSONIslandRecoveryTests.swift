// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Zero-execution recovery of content serialized into a generic
/// `<script type="application/json">` data island (SvelteKit / Astro / Shopify /
/// structured islands), which modern frameworks use instead of a window global.
final class JSONIslandRecoveryTests: XCTestCase {
    private let url = URL(string: "https://example.com/story")!

    private var longBody: String {
        "<p>" + String(repeating: "This paragraph was serialized into a JSON data island by the framework rather than rendered into the initial HTML, and it is padded well past the four-hundred-character body threshold so payload recovery treats it as the real article. ", count: 3) + "</p>"
    }

    func testRecoversBodyFromJSONIsland() throws {
        let html = """
        <html><head><title>Shell</title></head><body><div id=app>Loading…</div>
        <script type="application/json" id="__DATA__">
        {"page":{"article":{"headline":"Island Title","author":"Ada Lovelace","datePublished":"2026-01-02","content":"\(longBody)"}}}
        </script></body></html>
        """
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: html, url: url))
        XCTAssertEqual(recovered.source, "payload/json-island")
        XCTAssertEqual(recovered.title, "Island Title")
        XCTAssertEqual(recovered.author, "Ada Lovelace")
        XCTAssertTrue(recovered.hasSubstantialBody)
    }

    func testThinPageRescuedThroughExtractorChain() throws {
        // A skeleton body plus a JSON island — the whole extractor chain should
        // adopt the island rather than reporting the page as empty.
        let html = """
        <html><head><title>App</title></head><body><main id=root></main>
        <script type="application/json">
        {"props":{"post":{"title":"Rescued From an Island","body":"\(longBody)"}}}
        </script></body></html>
        """
        let document = PageReader.extractHTMLDocument(html: html, url: url)
        XCTAssertEqual(document.extractor, "payload/json-island")
        XCTAssertFalse(document.isThin, "expected a substantial body, got: \(document.body)")
    }

    func testNextDataStillWins() throws {
        // The dedicated __NEXT_DATA__ handler must still take precedence.
        let html = """
        <html><body><div id=__next></div>
        <script id="__NEXT_DATA__" type="application/json">
        {"props":{"pageProps":{"article":{"headline":"From Next Data","body":"\(longBody)"}}}}
        </script></body></html>
        """
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: html, url: url))
        XCTAssertEqual(recovered.source, "payload/next-data")
    }
}

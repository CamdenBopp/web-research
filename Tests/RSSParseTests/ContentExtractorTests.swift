// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import HTMLDOM
@testable import FullTextRSS

final class ContentExtractorTests: XCTestCase {
    private func fixtureURL(_ name: String, _ ext: String?) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext,
                                        subdirectory: "Fixtures"))
    }

    private func makeExtractor() throws -> ContentExtractor {
        let dir = try fixtureURL("siteconfig", nil)
        return ContentExtractor(store: SiteConfigStore(path: dir.path))
    }

    func testSiteConfigParsing() {
        let config = SiteConfig.buildFromString("""
        title: //h1
        body: //div[@id='main']
        strip: //aside
        strip_id_or_class: promo
        prune: no
        tidy: yes
        find_string: <span class="x">
        replace_string:
        http_header(user-agent): Mozilla/5.2
        test_url: http://example.net/test
        """)
        XCTAssertEqual(config.title, ["//h1"])
        XCTAssertEqual(config.body, ["//div[@id='main']"])
        XCTAssertEqual(config.strip, ["//aside"])
        XCTAssertEqual(config.stripIdOrClass, ["promo"])
        XCTAssertEqual(config.prune, false)
        XCTAssertEqual(config.tidy, true)
        XCTAssertEqual(config.findString, ["<span class=\"x\">"].map { _ in "<span class=\"x\">" }.map { $0.replacingOccurrences(of: "\"", with: "\"") })
        XCTAssertEqual(config.httpHeader["user-agent"], "Mozilla/5.2")
        XCTAssertEqual(config.testUrl, ["http://example.net/test"])
    }

    func testSiteConfigStoreLookup() throws {
        let dir = try fixtureURL("siteconfig", nil)
        let store = SiteConfigStore(path: dir.path)
        let config = try XCTUnwrap(store.build("example.com"))
        XCTAssertEqual(config.title.first, "//h1[@class='entry-title']")
        // www. prefix resolves to the same host file.
        XCTAssertNotNil(store.build("www.example.com"))
        XCTAssertNil(store.build("no-such-host.invalid"))
    }

    func testSiteConfigExtraction() throws {
        let html = try String(contentsOf: fixtureURL("article-simple", "html"), encoding: .utf8)
        let extractor = try makeExtractor()
        let ok = extractor.process(html: html, url: "https://example.com/articles/first")
        XCTAssertTrue(ok)

        XCTAssertEqual(extractor.getTitle(), "Widget Prices Fall")
        XCTAssertEqual(extractor.getAuthors().first, "Jane Writer")

        let date = try XCTUnwrap(extractor.getDate())
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        XCTAssertEqual([comps.year, comps.month, comps.day], [2026, 7, 27])

        let body = try XCTUnwrap(extractor.getContent())
        let text = body.textContent
        XCTAssertTrue(text.contains("Widget Institute"))
        // strip: //div[@id='sidebar'] must not leak into the body match's
        // subtree (the body XPath already excludes it here, but the strip
        // directives must at minimum not break extraction).
        XCTAssertFalse(text.contains("Other story"))

        // Open Graph pairs parsed from <meta property="og:*">.
        XCTAssertEqual(extractor.getOpenGraph()["og:title"], "Widget Prices Fall")
    }

    func testReadabilityFallbackWhenNoSiteConfig() throws {
        // Host without a site config file: global.txt applies, otherwise
        // extraction falls back to Readability's scoring.
        let html = try String(contentsOf: fixtureURL("001", "html"), encoding: .utf8)
        let extractor = try makeExtractor()
        let ok = extractor.process(html: html, url: "https://nicolas.perriault.net/code/2013/get-your-frontend-javascript-code-covered/")
        XCTAssertTrue(ok)
        let body = try XCTUnwrap(extractor.getContent())
        XCTAssertTrue(body.textContent.contains("code coverage"))
    }

    func testNativeAdDetection() throws {
        let extractor = try makeExtractor()
        extractor.setUserSubmittedConfig("""
        body: //article
        native_ad_clue: //span[@class='sponsored']
        """)
        let html = """
        <html><body><article><span class="sponsored">Sponsored</span>
        <p>Advertorial text goes here and continues for a while to look real.</p>
        </article></body></html>
        """
        extractor.process(html: html, url: "https://ads.example.net/story")
        XCTAssertTrue(extractor.isNativeAd())
    }
}

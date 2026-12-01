// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit
import SiteConfigData

final class FullTextExtractionTests: XCTestCase {
    private let articleHTML = """
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <title>Widget Prices Fall — Example News</title>
    <meta property="og:title" content="Widget Prices Fall">
    <meta property="og:description" content="Widget prices fell sharply this quarter.">
    <meta name="author" content="Jane Writer">
    <meta property="article:published_time" content="2026-07-27T09:00:00Z">
    </head>
    <body>
    <div id="header"><h1>Example News</h1><ul class="nav"><li><a href="/">Home</a></li></ul></div>
    <div id="content" class="article-body hentry">
      <h1 class="entry-title">Widget Prices Fall</h1>
      <div class="entry-content">
        <p>Widget prices fell sharply this quarter, according to a new report released on Monday. Analysts said the decline was driven by oversupply and cooling demand across all major markets.</p>
        <p>The report, published by the <a href="/orgs/widget-institute">Widget Institute</a>, shows a 14 percent drop in average selling prices. Manufacturers have begun cutting production in response to the sustained weakness.</p>
        <p>“We expect prices to stabilise by early next year,” said the institute's chief economist, noting that inventories are already starting to shrink.</p>
        <img src="/images/widgets.jpg" alt="Widgets on a conveyor belt">
        <p>Consumer advocates welcomed the news, saying cheaper widgets would benefit households ahead of the holiday season.</p>
      </div>
    </div>
    <div id="footer">Copyright 2026 Example News. <a href="/about">About</a></div>
    </body>
    </html>
    """

    func testBundledSiteConfigRulesPresent() throws {
        let dir = try XCTUnwrap(SiteConfigData.directoryURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(files.count > 1000, "expected the ftr-site-config rule set, got \(files.count) files")
        XCTAssertTrue(files.contains("global.txt"))
        XCTAssertTrue(files.contains("theguardian.com.txt"))
    }

    func testExtractsArticleWithMetadata() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/articles/first"))
        let document = try XCTUnwrap(FullTextExtraction.extract(html: articleHTML, url: url))

        XCTAssertEqual(document.title, "Widget Prices Fall")
        XCTAssertEqual(document.extractor, "fivefilters")
        XCTAssertTrue(document.published?.hasPrefix("2026-07-27") ?? false)
        XCTAssertTrue(document.body.contains("Widget prices fell sharply this quarter"))
        XCTAssertTrue(document.body.contains("Widget Institute"))
        XCTAssertFalse(document.body.contains("Copyright 2026 Example News"))
        // stripImages: no image markup or markdown should survive.
        XCTAssertFalse(document.body.contains("widgets.jpg"))
        XCTAssertFalse(document.isThin)
    }

    func testRenderedFrontMatter() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/articles/first"))
        let document = try XCTUnwrap(FullTextExtraction.extract(html: articleHTML, url: url))
        let rendered = document.rendered(url: url)

        XCTAssertTrue(rendered.hasPrefix("---\ntitle: \"Widget Prices Fall\"\n"), String(rendered.prefix(120)))
        XCTAssertTrue(rendered.contains("site: \"example.com\""))
        XCTAssertTrue(rendered.contains("extractor: \"fivefilters\""))
        XCTAssertTrue(rendered.contains("kind: \"article\""))
    }

    func testReturnsNilOnAppShell() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/spa"))
        let shell = "<html><head><title>App</title></head><body><div id=\"root\"></div><noscript>Enable JS</noscript></body></html>"
        XCTAssertNil(FullTextExtraction.extract(html: shell, url: url),
                     "app shells must fall through to the next extractor")
    }

    func testPipelineFallsBackAndWarnsOnAppShell() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/spa"))
        let shell = "<html><head><title>App</title></head><body><div id=\"root\"></div></body></html>"
        var document = PageReader.extractHTMLDocument(html: shell, url: url)
        XCTAssertTrue(document.isThin)
        // The pipeline (not tested over the network here) appends the shell
        // warning; simulate its final step.
        document.warnings.append("Extraction found almost no text — this page is likely rendered with JavaScript.")
        let rendered = document.rendered(url: url)
        XCTAssertTrue(rendered.contains("warnings:"))
        XCTAssertTrue(rendered.contains("likely rendered with JavaScript"))
    }
}

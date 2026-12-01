// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import HTMLDOM
@testable import Readability

final class ReadabilityTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext,
                                                  subdirectory: "Fixtures"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testSimpleArticleExtraction() throws {
        let html = try fixture("article-simple", "html")
        let r = Readability(html: html, url: "https://example.com/articles/first")
        XCTAssertTrue(r.initialize())

        let content = try XCTUnwrap(r.getContent())
        let text = content.textContent
        XCTAssertTrue(text.contains("Widget prices fell sharply this quarter"))
        XCTAssertTrue(text.contains("Consumer advocates welcomed the news"))
        // Sidebar/footer boilerplate should not survive extraction.
        XCTAssertFalse(text.contains("Copyright 2026 Example News"))

        let title = try XCTUnwrap(r.getTitle())
        XCTAssertTrue(title.textContent.contains("Widget Prices Fall"))
    }

    func testBlogArticleExtraction() throws {
        let html = try fixture("001", "html")
        let r = Readability(html: html, url: "https://nicolas.perriault.net/code/2013/get-your-frontend-javascript-code-covered/")
        XCTAssertTrue(r.initialize())

        let content = try XCTUnwrap(r.getContent())
        XCTAssertTrue(content.textContent.utf8.count > 500)
        XCTAssertTrue(content.textContent.contains("code coverage"))
        let title = try XCTUnwrap(r.getTitle())
        XCTAssertTrue(title.textContent.contains("Frontend JavaScript"))
    }

    func testRealWorldPages() throws {
        // Large real-world pages: extraction must succeed and produce
        // substantial content without crashing or hanging.
        for (name, marker) in [("bbc-1", "gun"), ("wikipedia", "Mozilla")] {
            let html = try fixture(name, "html")
            let r = Readability(html: html, url: "https://example.org/\(name)")
            XCTAssertTrue(r.initialize(), "extraction failed for \(name)")
            let content = try XCTUnwrap(r.getContent())
            XCTAssertTrue(content.textContent.utf8.count > 250, "content too short for \(name)")
            XCTAssertTrue(content.textContent.localizedCaseInsensitiveContains(marker),
                          "marker '\(marker)' missing for \(name)")
        }
    }

    func testTitleSeparatorHandling() {
        let html = """
        <html><head><title>My Greatest Article Headline Today | Example Site</title></head>
        <body><p>\(String(repeating: "Sentence with words, and commas. ", count: 30))</p></body></html>
        """
        let r = Readability(html: html)
        r.initialize()
        XCTAssertEqual(r.getTitle()?.textContent, "My Greatest Article Headline Today")
    }

    func testDoubleBrConversion() {
        // The constructor turns double <br>s into paragraph breaks.
        let body = String(repeating: "One long sentence, with commas, to score. ", count: 10)
        let html = "<html><body><p>\(body)<br><br>\(body)</p></body></html>"
        let r = Readability(html: html)
        XCTAssertTrue(r.initialize())
        let paragraphs = r.getContent()?.getElementsByTagName("p").count ?? 0
        XCTAssertTrue(paragraphs >= 2, "expected <br><br> to split into paragraphs")
    }

    func testFootnoteConversion() throws {
        let html = try fixture("article-simple", "html")
        let r = Readability(html: html, url: "https://example.com/articles/first")
        r.convertLinksToFootnotes = true
        XCTAssertTrue(r.initialize())
        let content = try XCTUnwrap(r.getContent())
        let footnotes = content.getElementsByTagName("ol")
            .first { $0.getAttribute("id") == "readability-footnotes-list" }
        XCTAssertNotNil(footnotes, "footnote list should be appended")
        XCTAssertTrue(content.textContent.contains("Widget Institute"))
    }

    func testUnparseableContentReportsFailure() {
        let r = Readability(html: "<html><body><p>tiny</p></body></html>")
        XCTAssertFalse(r.initialize())
        // PHP still returns a stub content div on failure.
        XCTAssertTrue(r.getContent()?.textContent.contains("unable to parse") ?? false)
    }
}

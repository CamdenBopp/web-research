// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class MarkdownRendererTests: XCTestCase {
    func testPreservesSpacesAroundInlineElements() throws {
        let html = "<p>see <a href=\"https://example.com/rss\">RSS</a> for details, a replacement for <code>XHR</code> today</p>"
        let markdown = try DefuddleMarkdownRenderer.render(html: html, baseURL: nil)
        XCTAssertTrue(markdown.contains("see [RSS](https://example.com/rss) for details"), markdown)
        XCTAssertTrue(markdown.contains("replacement for `XHR` today"), markdown)
    }

    func testDropsEmptyAnchors() throws {
        // The wrapper anchor survives image stripping with no text content.
        let html = "<p><a href=\"https://camo.example.com/badge\"></a>Real opening sentence.</p>"
        let markdown = try DefuddleMarkdownRenderer.render(html: html, baseURL: nil)
        XCTAssertFalse(markdown.contains("camo.example.com"), markdown)
        XCTAssertTrue(markdown.contains("Real opening sentence."))
    }

    func testNoWhitespaceOnlyLines() throws {
        let html = "<div> <div> </div> <p>First.</p> <div> </div> <p>Second.</p> </div>"
        let markdown = try DefuddleMarkdownRenderer.render(html: html, baseURL: nil)
        for line in markdown.components(separatedBy: "\n") {
            XCTAssertTrue(line.isEmpty || !line.trimmingCharacters(in: .whitespaces).isEmpty,
                          "whitespace-only line in: \(markdown.debugDescription)")
        }
        XCTAssertFalse(markdown.contains("\n\n\n"))
    }
}

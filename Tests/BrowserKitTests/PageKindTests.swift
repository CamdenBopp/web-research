// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit
import FullTextRSS

final class PageKindTests: XCTestCase {
    func testFeedRendersAsLinkList() throws {
        let rss = """
        <?xml version="1.0"?>
        <rss version="2.0"><channel>
        <title>Example Feed</title>
        <description>News from Example</description>
        <link>https://example.com/</link>
        <item><title>First Story</title><link>https://example.com/1</link>
          <description>&lt;p&gt;Summary one&lt;/p&gt;</description>
          <pubDate>Mon, 27 Jul 2026 09:00:00 GMT</pubDate></item>
        <item><title>Second Story</title><link>https://example.com/2</link></item>
        </channel></rss>
        """
        let data = Data(rss.utf8)
        XCTAssertTrue(FeedParser.looksLikeFeed(contentType: "application/rss+xml", data: data))
        let feed = try FeedParser.parse(data: data)
        let url = try XCTUnwrap(URL(string: "https://example.com/feed"))
        let rendered = PageReader.renderFeed(feed, url: url)

        XCTAssertTrue(rendered.contains("kind: \"feed\""))
        XCTAssertTrue(rendered.contains("title: \"Example Feed\""))
        XCTAssertTrue(rendered.contains("- [First Story](https://example.com/1)"))
        XCTAssertTrue(rendered.contains("Summary one"))
        XCTAssertTrue(rendered.contains("is a feed, not an article"))
    }

    func testRedirectStubDetection() throws {
        let base = try XCTUnwrap(URL(string: "https://blog.example.com/2016/post.html"))

        let metaRefresh = """
        <!doctype html><meta charset="utf-8"><title>Redirect</title>
        <noscript><meta http-equiv="refresh" content="0; url=https://blog.example.com/2016/post/"></noscript>
        <p><a href="https://blog.example.com/2016/post/">Click here</a> to be redirected.</p>
        """
        XCTAssertEqual(PageReader.redirectTargetURL(inHTML: metaRefresh, baseURL: base)?.absoluteString,
                       "https://blog.example.com/2016/post/")

        let scriptRedirect = "<html><script>window.location.replace(\"/moved-here\");</script></html>"
        XCTAssertEqual(PageReader.redirectTargetURL(inHTML: scriptRedirect, baseURL: base)?.absoluteString,
                       "https://blog.example.com/moved-here")

        // Self-referencing targets must not loop.
        let selfRef = "<meta http-equiv=\"refresh\" content=\"0; url=https://blog.example.com/2016/post.html\">"
        XCTAssertNil(PageReader.redirectTargetURL(inHTML: selfRef, baseURL: base))

        // Ordinary pages with no redirect markers.
        XCTAssertNil(PageReader.redirectTargetURL(inHTML: "<html><body><p>Article</p></body></html>", baseURL: base))

        // Non-web schemes are refused.
        let evil = "<meta http-equiv=\"refresh\" content=\"0; url=file:///etc/passwd\">"
        XCTAssertNil(PageReader.redirectTargetURL(inHTML: evil, baseURL: base))
    }

    func testAMPAlternateURLResolution() throws {
        let base = try XCTUnwrap(URL(string: "https://example.com/story"))
        let html = "<html><head><link rel=\"amphtml\" href=\"/story/amp\"></head><body></body></html>"
        XCTAssertEqual(PageReader.ampAlternateURL(inHTML: html, baseURL: base)?.absoluteString,
                       "https://example.com/story/amp")

        let none = "<html><head></head><body></body></html>"
        XCTAssertNil(PageReader.ampAlternateURL(inHTML: none, baseURL: base))

        // Self-referencing amphtml must not trigger a refetch loop.
        let selfRef = "<html><head><link rel=\"amphtml\" href=\"https://example.com/story\"></head></html>"
        XCTAssertNil(PageReader.ampAlternateURL(inHTML: selfRef, baseURL: base))
    }
}

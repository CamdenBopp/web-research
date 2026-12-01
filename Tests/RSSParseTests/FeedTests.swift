// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import FullTextRSS

final class FeedTests: XCTestCase {
    private func fixtureData(_ name: String, _ ext: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext,
                                                  subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testParseRSS2() throws {
        let feed = try FeedParser.parse(data: fixtureData("sample-rss2", "xml"))
        XCTAssertEqual(feed.title, "Example News & Views")
        XCTAssertEqual(feed.link, "https://example.com/")
        XCTAssertEqual(feed.language, "en-us")
        XCTAssertFalse(feed.isAtom)
        XCTAssertEqual(feed.items.count, 2)

        let first = feed.items[0]
        XCTAssertEqual(first.title, "First article — big news")
        XCTAssertEqual(first.permalink, "https://example.com/articles/first")
        XCTAssertEqual(first.guid, "example-guid-001")
        XCTAssertEqual(first.author, "Jane Writer")
        XCTAssertEqual(first.contentHTML, "<p>Partial <em>content</em> from the feed.</p>")
        XCTAssertNotNil(first.date)

        XCTAssertEqual(feed.items[1].title, "Second article")
    }

    func testParseAtom() throws {
        let feed = try FeedParser.parse(data: fixtureData("sample-atom", "xml"))
        XCTAssertTrue(feed.isAtom)
        XCTAssertEqual(feed.title, "Atom Test Feed")
        XCTAssertEqual(feed.items.count, 1)

        let entry = feed.items[0]
        XCTAssertEqual(entry.title, "Atom entry one")
        XCTAssertEqual(entry.permalink, "https://example.org/entries/one")
        XCTAssertEqual(entry.author, "Alex Author")
        XCTAssertEqual(entry.contentHTML, "<p>Full <strong>Atom</strong> content.</p>")
        XCTAssertNotNil(entry.date)
    }

    func testNotAFeedThrows() {
        let html = Data("<html><body>not a feed</body></html>".utf8)
        XCTAssertThrowsError(try FeedParser.parse(data: html))
        XCTAssertFalse(FeedParser.looksLikeFeed(contentType: "text/html", data: html))
    }

    func testFeedWriterRSS2Output() {
        let writer = FeedWriter()
        writer.setTitle("Out & About")
        writer.setDescription("Test output")
        writer.setLink("https://example.com/")
        writer.setSelf("https://example.com/feed")

        let item = writer.createNewItem()
        item.setTitle("Item <1>")
        item.setLink("https://example.com/articles/first")
        item.setDescription("<p>Full content</p>")
        item.setDate(Date(timeIntervalSince1970: 1_785_500_000))
        item.addElement("guid", "example-guid-001", [(name: "isPermaLink", value: "false")])
        writer.addItem(item)

        let xml = writer.generateFeed()
        XCTAssertTrue(xml.contains("<rss version=\"2.0\""))
        XCTAssertTrue(xml.contains("<title>Out &amp; About</title>"))
        XCTAssertTrue(xml.contains("Item &lt;1&gt;"))
        XCTAssertTrue(xml.contains("&lt;p&gt;Full content&lt;/p&gt;"))
        XCTAssertTrue(xml.contains("example-guid-001"))
        XCTAssertTrue(xml.contains("isPermaLink=\"false\""))
        XCTAssertEqual(writer.contentTypeHeader, "text/xml; charset=UTF-8")
    }

    func testHttpClientHelpers() {
        XCTAssertEqual(HttpClient.validateURL("https://example.com/a?b=c"),
                       "https://example.com/a?b=c")
        XCTAssertNil(HttpClient.validateURL("not a url"))

        let client = HttpClient()
        XCTAssertEqual(client.removeFragment("https://example.com/a#frag"), "https://example.com/a")
        XCTAssertEqual(client.rewriteHashbangFragment("https://example.com/#!path"),
                       "https://example.com/?_escaped_fragment_=path")
        // Per-host user-agent mapping: exact host, then .suffix wildcard.
        client.userAgentMap = [".example.org": "SpecialBot/1.0"]
        XCTAssertEqual(client.userAgent(for: URL(string: "https://sub.example.org/x")!), "SpecialBot/1.0")
        XCTAssertEqual(client.userAgent(for: URL(string: "https://other.net/")!), client.userAgentDefault)
    }

    func testNormalizeInputURL() {
        XCTAssertEqual(FullTextFeedGenerator.normalizeInputURL("example.com/feed")?.absoluteString,
                       "http://example.com/feed")
        XCTAssertEqual(FullTextFeedGenerator.normalizeInputURL("feed://example.com/x")?.absoluteString,
                       "http://example.com/x")
        // PHP prepends http:// to anything non-http(s); spaces still fail URL parsing.
        XCTAssertNil(FullTextFeedGenerator.normalizeInputURL("not a url"))
    }
}

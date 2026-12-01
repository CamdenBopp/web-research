// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class PayloadRecoveryTests: XCTestCase {
    private let longBody = String(repeating: "Sentences of recovered article text flow here, one after another. ", count: 12)

    // MARK: - JSON-LD

    func testRecoversJSONLDArticle() throws {
        let html = """
        <html><head>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@graph":[
          {"@type":"Organization","name":"Example News"},
          {"@type":"NewsArticle","headline":"Payload Headline",
           "author":[{"@type":"Person","name":"A. Reporter"},{"@type":"Person","name":"B. Editor"}],
           "datePublished":"2026-08-01T10:00:00Z",
           "description":"A story recovered from JSON-LD.",
           "articleBody":"\(longBody)"}
        ]}
        </script>
        </head><body><div id="app"></div></body></html>
        """
        let url = try XCTUnwrap(URL(string: "https://news.example.com/story"))
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: html, url: url))

        XCTAssertEqual(recovered.source, "payload/json-ld")
        XCTAssertEqual(recovered.title, "Payload Headline")
        XCTAssertEqual(recovered.author, "A. Reporter, B. Editor")
        XCTAssertEqual(recovered.published, "2026-08-01T10:00:00Z")
        XCTAssertTrue(recovered.hasSubstantialBody)
        XCTAssertTrue(recovered.bodyText?.contains("recovered article text") ?? false)
    }

    // MARK: - __NEXT_DATA__

    func testRecoversNextDataBody() throws {
        let html = """
        <html><body><div id="__next"></div>
        <script id="__NEXT_DATA__" type="application/json">
        {"props":{"pageProps":{"article":{
          "headline":"Next Headline",
          "publishedAt":"2026-07-30",
          "content":"<p>\(longBody)</p>"
        }}},"page":"/story/[slug]"}
        </script>
        </body></html>
        """
        let url = try XCTUnwrap(URL(string: "https://spa.example.com/story/one"))
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: html, url: url))

        XCTAssertEqual(recovered.source, "payload/next-data")
        XCTAssertEqual(recovered.title, "Next Headline")
        XCTAssertEqual(recovered.published, "2026-07-30")
        XCTAssertTrue(recovered.hasSubstantialBody)
        XCTAssertNotNil(recovered.bodyHTML, "markup-bearing field should be recognized as HTML")
    }

    // MARK: - State objects via the tolerant parser

    func testRecoversInitialStateWithJSQuirks() throws {
        let html = """
        <html><body><div id="root"></div>
        <script>
        window.__INITIAL_STATE__ = {
          article: {
            title: 'Quirky Title',      // unquoted keys, single quotes, comment
            datePublished: '2026-06-15',
            body: '<p>\(longBody)</p>',
            tags: ['a', 'b',],
            draft: undefined,
          },
        };
        </script>
        </body></html>
        """
        let url = try XCTUnwrap(URL(string: "https://spa.example.com/quirks"))
        let recovered = try XCTUnwrap(PayloadRecovery.recover(html: html, url: url))

        XCTAssertEqual(recovered.source, "payload/state")
        XCTAssertEqual(recovered.title, "Quirky Title")
        XCTAssertEqual(recovered.published, "2026-06-15")
        XCTAssertTrue(recovered.hasSubstantialBody)
    }

    func testNothingRecoveredFromPlainPage() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/plain"))
        XCTAssertNil(PayloadRecovery.recover(html: "<html><body><p>Hi</p></body></html>", url: url))
    }

    // MARK: - Pipeline integration

    func testPipelineUsesPayloadWhenExtractorsFail() throws {
        let html = """
        <html><head><title>Shell</title>
        <script type="application/ld+json">
        {"@type":"BlogPosting","headline":"Rescued","datePublished":"2026-05-05","articleBody":"\(longBody)"}
        </script>
        </head><body><div id="app"></div></body></html>
        """
        let url = try XCTUnwrap(URL(string: "https://spa.example.com/rescued"))
        let document = PageReader.extractHTMLDocument(html: html, url: url)

        XCTAssertEqual(document.extractor, "payload/json-ld")
        XCTAssertEqual(document.title, "Rescued")
        XCTAssertFalse(document.isThin)
    }

    // MARK: - JSLiteral

    func testJSLiteralParsesTolerantSyntax() throws {
        let source = """
        { a: 1, 'b': "two", c: [3, 4,], d: { nested: true }, e: null, f: undefined,
          g: -2.5e3, h: 0xff, /* block comment */ i: `tick` }
        """
        let value = try XCTUnwrap(JSLiteral.parse(source) as? [String: Any])
        XCTAssertEqual(value["a"] as? Int, 1)
        XCTAssertEqual(value["b"] as? String, "two")
        XCTAssertEqual((value["c"] as? [Any])?.count, 2)
        XCTAssertEqual((value["d"] as? [String: Any])?["nested"] as? Bool, true)
        XCTAssertTrue(value["e"] is NSNull)
        XCTAssertTrue(value["f"] is NSNull)
        XCTAssertEqual(value["g"] as? Double, -2500)
        XCTAssertEqual(value["h"] as? UInt64, 255)
        XCTAssertEqual(value["i"] as? String, "tick")
    }

    func testJSLiteralRejectsCode() {
        XCTAssertNil(JSLiteral.parse("function(){ return 1 }"))
        XCTAssertNil(JSLiteral.parse("{ a: window.foo }"))
    }

    func testBalancedSliceHonorsStringsAndComments() throws {
        let text = Array("prefix { a: \"}\", b: '{', /* } */ c: { d: 1 } } suffix")
        let start = try XCTUnwrap(text.firstIndex(of: "{"))
        let slice = try XCTUnwrap(JSLiteral.balancedSlice(in: text, from: start))
        XCTAssertTrue(slice.hasSuffix("}"))
        XCTAssertTrue(slice.contains("d: 1"))
        XCTAssertFalse(slice.contains("suffix"))
    }
}

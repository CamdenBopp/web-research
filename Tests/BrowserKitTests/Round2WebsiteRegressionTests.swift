// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class Round2WebsiteRegressionTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: nil,
                     subdirectory: "Fixtures/WebsiteRegressions/Round2")))
    }

    func testAppleDocumentationUsesDeclaredDeploymentBaseAndKeepsDeclaration() async throws {
        let url = URL(string: "https://developer.apple.com/documentation/swift/array")!
        let shell = try fixture("apple-docc-shell.html")
        XCTAssertEqual(DocCRecovery.dataURL(html: String(decoding: shell, as: UTF8.self), pageURL: url)?.absoluteString,
                       "https://developer.apple.com/tutorials/data/documentation/swift/array.json")
        let transport = Routes(routes: [
            url.absoluteString: ("text/html", shell),
            "https://developer.apple.com/tutorials/data/documentation/swift/array.json": ("application/json", try fixture("apple-array.json"))
        ])
        let result = try await PageSession(transport: transport).fetch(url)
        XCTAssertEqual(result.finalURL, url)
        XCTAssertTrue(result.text.contains("payload/docc"))
        XCTAssertTrue(result.text.contains("```swift\n@frozen struct Array<Element>\n```"))
        XCTAssertTrue(result.text.contains("An ordered, random-access collection."))
        XCTAssertFalse(result.text.contains("likely rendered with JavaScript"))
    }

    func testAppleMethodKeepsParameterDescriptionsAndReturnValue() throws {
        let url = URL(string: "https://developer.apple.com/documentation/foundation/urlsession/data(for:delegate:)")!
        let document = try XCTUnwrap(DocCRecovery.document(data: try fixture("apple-method.json"), pageURL: url))
        XCTAssertTrue(document.body.contains("## Parameters"))
        XCTAssertTrue(document.body.contains("### `request`"))
        XCTAssertTrue(document.body.contains("request-specific information"))
        XCTAssertTrue(document.body.contains("### `delegate`"))
        XCTAssertTrue(document.body.contains("authentication challenge callbacks"))
        XCTAssertTrue(document.body.contains("Return Value"))
        XCTAssertTrue(document.body.contains("func data(for request: URLRequest"))
    }

    func testDocCDataURLPreservesCaseOfDeploymentPrefix() {
        let shell = "<base href='/MyDocs/'><script src='chunk-vendors.js'></script><script src='index.js'></script><div id='app'></div>"
        let page = URL(string: "https://example.com/MyDocs/documentation/Thing")!
        XCTAssertEqual(DocCRecovery.dataURL(html: shell, pageURL: page)?.path, "/MyDocs/data/documentation/thing.json")
    }

    func testWCAGKeepsNormativeCriteriaInsteadOfOnlyAcknowledgments() throws {
        let html = String(decoding: try fixture("wcag22-excerpts.html"), as: UTF8.self)
        let document = PageReader.extractHTMLDocument(html: html, url: URL(string: "https://www.w3.org/TR/WCAG22/")!)
        XCTAssertEqual(document.extractor, "semantic/specification")
        XCTAssertTrue(document.body.contains("1.1.1"))
        XCTAssertTrue(document.body.contains("Non-text Content"))
        XCTAssertTrue(document.body.contains("Focus Not Obscured (Minimum)"))
        XCTAssertTrue(document.body.contains("Acknowledgments"))
    }

    func testRFCIncludesGETAnd400SectionsInsteadOfOnlyContributorNames() throws {
        let html = String(decoding: try fixture("rfc9110-excerpts.html"), as: UTF8.self)
        let document = PageReader.extractHTMLDocument(html: html, url: URL(string: "https://www.rfc-editor.org/rfc/rfc9110.html")!)
        XCTAssertEqual(document.kind, "specification")
        XCTAssertTrue(document.body.contains("The GET method requests transfer"))
        XCTAssertTrue(document.body.contains("400 (Bad Request)"))
        XCTAssertTrue(document.body.contains("Acknowledgements"))
        XCTAssertFalse(document.body.contains("[¶]"))
    }

    func testUnknownGeneratorDoesNotTriggerSpecificationExtraction() {
        let html = "<meta name='generator' content='WordPress'><p>Ordinary site.</p>"
        XCTAssertNil(SemanticPageRecovery.specification(html: html, url: URL(string: "https://example.com/")!))
    }

    func testLongPlainTextIsBoundedAndReportsTruncation() async throws {
        let url = URL(string: "https://example.com/large.txt")!
        let text = String(repeating: "A", count: 1_000_050)
        let result = try await PageSession(transport: Routes(routes: [url.absoluteString: ("text/plain", Data(text.utf8))])).fetch(url)
        XCTAssertEqual(result.text.count, 1_000_000)
        XCTAssertTrue(result.text.contains("Content truncated"))
        XCTAssertTrue(result.text.contains("Later content is not available"))
    }

    func testPlainTextHonorsEncodingInsteadOfCorruptingUTF16() async throws {
        let url = URL(string: "https://example.com/unicode.txt")!
        let text = "Résumé — 日本語 and café"
        let data = try XCTUnwrap(text.data(using: .utf16))
        let result = try await PageSession(transport: Routes(routes: [url.absoluteString: ("text/plain; charset=utf-16", data)])).fetch(url)
        XCTAssertEqual(result.text, text)
    }

    func testHTMLByteLimitIsReported() async throws {
        let url = URL(string: "https://example.com/large.html")!
        let article = "<html><head><title>Large source</title></head><body><article><p>" +
            String(repeating: "Readable article content remains at the start of this unusually large document. ", count: 8) +
            "</p></article><!--" + String(repeating: "padding ", count: 190_000) + "--></body></html>"
        let redirectURL = URL(string: "https://example.com/redirect")!
        let redirect = "<meta http-equiv='refresh' content='0; url=\(url.absoluteString)'>"
        let session = PageSession(transport: Routes(routes: [
            url.absoluteString: ("text/html", Data(article.utf8)),
            redirectURL.absoluteString: ("text/html", Data(redirect.utf8))
        ]))
        let direct = try await session.fetch(url)
        let redirected = try await session.fetch(redirectURL)
        for result in [direct, redirected] {
            XCTAssertTrue(result.text.contains("Readable article content"))
            XCTAssertTrue(result.text.contains("HTML source exceeded the 1500000-byte extraction limit"))
        }
    }

    func testYouTubeReturnsDescriptionAndDoesNotClaimTranscriptOrRunScripts() async throws {
        let url = URL(string: "https://www.youtube.com/watch?v=aircAruvnKk")!
        let result = try await PageSession(transport: Routes(routes: [url.absoluteString: ("text/html", try fixture("youtube-player.html"))])).fetch(url)
        XCTAssertTrue(result.text.contains("kind: \"video\""))
        XCTAssertTrue(result.text.contains("3Blue1Brown"))
        XCTAssertTrue(result.text.contains("## Video description"))
        XCTAssertTrue(result.text.contains("not a transcript"))
        XCTAssertFalse(result.text.contains("likely rendered with JavaScript"))
        XCTAssertFalse(result.text.contains("+jsdom"))
    }

    func testYouTubeDoesNotUseMetadataForAnotherVideo() throws {
        let html = String(decoding: try fixture("youtube-player.html"), as: UTF8.self)
        XCTAssertNil(VideoPageRecovery.extract(html: html, url: URL(string: "https://www.youtube.com/watch?v=other-video")!))
        XCTAssertNil(VideoPageRecovery.extract(html: html, url: URL(string: "https://example.com/watch?v=aircAruvnKk")!))
    }

    private struct Routes: HTTPTransport {
        let routes: [String: (String, Data)]
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard let (mime, body) = routes[request.url!.absoluteString] else { throw URLError(.resourceUnavailable) }
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                         headerFields: ["Content-Type": mime])!)
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import PDFKit
import CoreText
@testable import BrowserKit

actor ResearchTestTransport: HTTPTransport {
    struct Reply: Sendable {
        var body: Data
        var headers: [String: String] = ["Content-Type": "text/plain"]
        var status = 200
        init(_ text: String, headers: [String: String] = ["Content-Type": "text/plain"], status: Int = 200) {
            body = Data(text.utf8); self.headers = headers; self.status = status
        }
        init(data: Data, headers: [String: String]) { body = data; self.headers = headers }
    }
    var replies: [Reply]
    var requests: [URLRequest] = []
    init(_ replies: [Reply]) { self.replies = replies }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.resourceUnavailable) }
        let reply = replies.removeFirst()
        return (reply.body, HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!)
    }
}

final class ResearchDocumentTests: XCTestCase {
    func testTypedMetadataAndExactUnicodeHeadingCitationSurviveJSONRoundtrip() async throws {
        let quote = "Café 🦊 日本語 is exact evidence."
        let html = """
        <html><head><title>Evidence</title><meta property="article:published_time" content="2026-12-02T10:00:00Z"><meta name="author" content="A. Writer"></head>
        <body><article><h1 id="overview">Overview</h1><h2 id="analysis">Analysis</h2>
        <p>\(quote) \(String(repeating: "Detailed supporting prose is readable and retained in the article. ", count: 10))</p></article></body></html>
        """
        let result = try await PageSession(transport: ResearchTestTransport([.init(html, headers: ["Content-Type": "text/html", "ETag": "v1"])] )).fetch(URL(string: "https://example.com/evidence")!)
        XCTAssertEqual(result.document.title, "Evidence")
        XCTAssertEqual(result.author, "A. Writer")
        XCTAssertNotNil(result.publishedAt)
        XCTAssertEqual(result.document.http.etag, "v1")
        XCTAssertTrue(result.text.hasPrefix("---\n"))
        XCTAssertFalse(result.document.body.hasPrefix("---\n"))
        let citation = try XCTUnwrap(result.document.citation(for: quote))
        XCTAssertEqual(citation.quote, quote)
        XCTAssertEqual(citation.location.headingPath.last, "Analysis")
        XCTAssertEqual(citation.sourceURL.fragment, "analysis")
        let range = citation.location.range
        XCTAssertEqual((result.document.body as NSString).substring(with: NSRange(location: range.lowerBound, length: range.upperBound-range.lowerBound)), quote)
        let decoded = try JSONDecoder().decode(ResearchDocument.self, from: JSONEncoder().encode(result.document))
        XCTAssertEqual(decoded.citation(for: quote)?.id, citation.id)
        XCTAssertEqual(decoded.contentHash, result.document.contentHash)
        XCTAssertEqual(decoded.citations.map(\.id), result.document.citations.map(\.id))
    }
    func testPDFCitationIdentifiesSecondPageAndRepeatedQuoteOccurrence() async throws {
        let data = CFDataCreateMutable(nil, 0)!
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        for page in 1...2 {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x: 40, y: 700)
            let text = NSAttributedString(string: "Page \(page). Repeated evidence.", attributes: [NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 14, nil)])
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            context.endPDFPage()
        }
        context.closePDF()
        let result = try await PageSession(transport: ResearchTestTransport([.init(data: data as Data, headers: ["Content-Type": "application/pdf"])])).fetch(URL(string: "https://example.com/paper.pdf")!)
        XCTAssertEqual(result.kind, .pdf)
        let citation = try XCTUnwrap(result.document.citation(for: "Repeated evidence.", occurrence: 1))
        XCTAssertEqual(citation.location.pageNumber, 2)
        XCTAssertEqual(citation.sourceURL.fragment, "page=2")
        XCTAssertNil(result.document.citation(for: "Not in the paper"))
    }
    func testTranscriptCitationCarriesPreciseTimes() async throws {
        let result = try await PageSession(transcriptProvider: CaptionProvider()).fetch(URL(string: "https://youtu.be/aircAruvnKk")!)
        let citation = try XCTUnwrap(result.document.citation(for: "Caption evidence"))
        XCTAssertEqual(result.kind, .transcript)
        XCTAssertEqual(citation.location.startTime, 12.25)
        XCTAssertEqual(citation.location.endTime, 14.25)
        XCTAssertTrue(citation.sourceURL.absoluteString.contains("t=12s"))
    }
    func testStructuredResourceHasTypedBodyWithoutParsingFrontMatter() async throws {
        let result = try await PageSession(transport: ResearchTestTransport([.init("{\"value\":3}", headers: ["Content-Type":"application/json"])])).fetch(URL(string: "https://example.com/data.json")!)
        XCTAssertEqual(result.kind, .json)
        XCTAssertEqual(result.document.body, "{\"value\":3}")
        XCTAssertEqual(result.document.body, result.text)
    }
    func testLinkedRFCHeadingCreatesSectionCitation() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource:"rfc9110-excerpts.html",withExtension:nil,subdirectory:"Fixtures/WebsiteRegressions/Round2"))
        let transport = ResearchTestTransport([.init(data:try Data(contentsOf:fixture),headers:["Content-Type":"text/html"])])
        let result = try await PageSession(transport:transport).fetch(URL(string:"https://www.rfc-editor.org/rfc/rfc9110.html")!)
        let citation = try XCTUnwrap(result.document.citation(for:"The GET method requests transfer"))
        XCTAssertEqual(citation.sourceURL.fragment,"name-get")
        XCTAssertEqual(citation.location.headingPath.last,"9.3.1. GET")
    }
    private struct CaptionProvider: YouTubeTranscriptProvider {
        func transcript(for videoID: String) async throws -> YouTubeTranscript? {
            .init(videoID: videoID, segments: [.init(text: "Caption evidence", startTime: 12.25, duration: 2)])
        }
    }
}

final class ResearchSessionTests: XCTestCase {
    func testSearchMergesDuplicatesAndKeepsProviderDiagnostics() async throws {
        let session = ResearchSession(searchProvider: SearchFixture())
        let result = try await session.search("evidence", engines: [.web, .wikipedia, .google, .web])
        XCTAssertEqual(result.hits.count, 2)
        XCTAssertEqual(result.hits.first?.sources, ["web", "wikipedia"])
        XCTAssertFalse(result.hits.first!.url.absoluteString.contains("utm_"))
        XCTAssertTrue(result.diagnostics.contains { $0.contains("google") })
    }
    func testResearchSearchesThenFetchesAndRetainsIndividualErrors() async throws {
        let transport = BatchTransport()
        let session = ResearchSession(transport: transport, searchProvider: SearchFixture())
        let report = try await session.research("evidence", engines: [.web, .wikipedia], maximumSources: 2)
        XCTAssertEqual(report.sources.count, 2)
        XCTAssertNotNil(report.sources[0].document)
        XCTAssertEqual(report.sources[1].failure?.statusCode, 404)
        XCTAssertEqual(report.sources[1].failure?.code, .http)
    }
    func testBatchOrderAndGlobalPerHostLimits() async throws {
        let transport = BatchTransport()
        let options = ResearchOptions(maximumConcurrentRequests: 2, maximumRequestsPerHost: 1)
        let session = ResearchSession(options: options, transport: transport)
        let urls = ["https://a.test/1", "https://b.test/2", "https://a.test/3", "https://b.test/4"].map { URL(string:$0)! }
        let result = try await session.fetchAll(urls)
        XCTAssertEqual(result.map(\.url), urls)
        XCTAssertTrue(result.allSatisfy { $0.document != nil })
        let maxima = await transport.maxima()
        XCTAssertEqual(maxima.0, 2)
        XCTAssertTrue(maxima.1.values.allSatisfy { $0 == 1 })
    }
    func testSearchValidationAndCancellation() async throws {
        let session = ResearchSession(searchProvider: SearchFixture())
        do { _ = try await session.search(" "); XCTFail() } catch { XCTAssertEqual(error as? ResearchError, .emptyQuery) }
        do { _ = try await session.search("query", engines: []); XCTFail() } catch { XCTAssertEqual(error as? ResearchError, .noSearchEngines) }
        let task = Task { try await ResearchSession(searchProvider: SlowSearch()).search("slow") }
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
    }
    func testSearchAndFetchShareOneConcurrencyBudget() async throws {
        let probe = SharedProbe()
        let session = ResearchSession(options:.init(maximumConcurrentRequests:1), transport:probe, searchProvider:probe)
        async let search = session.search("query",engines:[.wikipedia])
        async let fetch = session.fetch(URL(string:"https://en.wikipedia.org/evidence")!)
        _ = try await (search,fetch)
        let maximum = await probe.maximum
        XCTAssertEqual(maximum,1)
    }
    private actor SharedProbe: HTTPTransport, ResearchSearchProvider {
        var active = 0, maximum = 0
        func pause() async throws { active += 1; maximum = max(active,maximum); defer { active -= 1 }; try await Task.sleep(for:.milliseconds(30)) }
        func search(_ query:String,engine:BrowserSearch.Engine) async throws -> BrowserSearch.Result {
            try await pause(); return .init(hits:[])
        }
        func data(for request:URLRequest) async throws -> (Data,URLResponse) {
            try await pause()
            return (Data("Evidence".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"text/plain"])!)
        }
    }
    private struct SearchFixture: ResearchSearchProvider {
        func search(_ query: String, engine: BrowserSearch.Engine) async throws -> BrowserSearch.Result {
            if engine == .google { throw URLError(.cannotConnectToHost) }
            return .init(hits: [
                .init(title:"Evidence", url:URL(string:"https://example.com/good?utm_source=\(engine.rawValue)")!, snippet:"A", sources:[engine.rawValue]),
                .init(title:"Missing", url:URL(string:"https://example.com/missing")!, snippet:"B", sources:[engine.rawValue])
            ])
        }
    }
    private struct SlowSearch: ResearchSearchProvider {
        func search(_ query: String, engine: BrowserSearch.Engine) async throws -> BrowserSearch.Result {
            try await Task.sleep(for: .seconds(10)); return .init(hits: [])
        }
    }
    private actor BatchTransport: HTTPTransport {
        var active = 0, maximum = 0
        var hosts: [String:Int] = [:], maximumHosts: [String:Int] = [:]
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let host = request.url!.host!
            active += 1; maximum = max(maximum, active)
            hosts[host,default:0] += 1; maximumHosts[host] = max(maximumHosts[host] ?? 0, hosts[host]!)
            defer { active -= 1; hosts[host]! -= 1 }
            try await Task.sleep(for: .milliseconds(40))
            return (Data("Evidence from \(request.url!.path)".utf8), HTTPURLResponse(url:request.url!, statusCode:request.url!.path == "/missing" ? 404 : 200, httpVersion:"HTTP/1.1", headerFields:["Content-Type":"text/plain"])!)
        }
        func maxima() -> (Int,[String:Int]) { (maximum,maximumHosts) }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class YouTubeTranscriptTests: XCTestCase {
    private let id = "aircAruvnKk"
    private var url: URL { URL(string: "https://www.youtube.com/watch?v=" + id)! }
    private func transcript(videoID: String = "aircAruvnKk") -> YouTubeTranscript {
        YouTubeTranscript(videoID: videoID, title: "Transcript title", author: "Channel", languageCode: "en",
                          isAutomaticallyGenerated: true, source: "fixture", segments: [
                            .init(text: "Second caption", startTime: 12.5, duration: 2),
                            .init(text: "First caption", startTime: 1, duration: 3),
                            .init(text: "Invalid caption", startTime: .nan),
                          ])
    }
    func testProviderTranscriptWorksWithoutFetchingHTMLAndCaches() async throws {
        let provider = Provider(value: transcript())
        let session = PageSession(transport: NeverHTTP(), transcriptProvider: provider)
        let result = try await session.fetch(url)
        XCTAssertTrue(result.text.contains("kind: \"transcript\""))
        XCTAssertTrue(result.text.contains("transcript/fixture"))
        XCTAssertTrue(result.text.contains("[00:01](https://www.youtube.com/watch?v=aircAruvnKk&t=1s) First caption"))
        XCTAssertTrue(result.text.contains("automatically generated"))
        XCTAssertTrue(result.text.contains("invalid caption segments were omitted"))
        let first = try XCTUnwrap(result.text.range(of: "First caption"))
        let second = try XCTUnwrap(result.text.range(of: "Second caption"))
        XCTAssertLessThan(first.lowerBound, second.lowerBound)
        XCTAssertFalse(result.wasCached)
        let again = try await session.fetch(url)
        XCTAssertTrue(again.wasCached)
        let calls = await provider.calls
        XCTAssertEqual(calls, 1)
    }
    func testStaticFetchSupportsProviderAndShortURL() async throws {
        let short = URL(string: "https://youtu.be/aircAruvnKk")!
        let result = try await PageFetch.fetch(short, transcriptProvider: Provider(value: transcript()))
        XCTAssertEqual(result.finalURL, url)
        XCTAssertTrue(result.text.contains("Transcript title"))
    }
    func testProviderFailureFallsBackToDescriptionWithReason() async throws {
        let result = try await PageSession(transport: DescriptionHTTP(), transcriptProvider: Provider(value: nil, failure: .unavailable)).fetch(url)
        XCTAssertTrue(result.text.contains("kind: \"video\""))
        XCTAssertTrue(result.text.contains("Transcript retrieval failed"))
        XCTAssertTrue(result.text.contains("Captions unavailable"))
        XCTAssertTrue(result.text.contains("not a transcript"))
    }
    func testMissingTranscriptFallsBackToDescription() async throws {
        let result = try await PageSession(transport: DescriptionHTTP(), transcriptProvider: Provider(value: nil)).fetch(url)
        XCTAssertTrue(result.text.contains("No transcript was available"))
        XCTAssertTrue(result.text.contains("Video description"))
    }
    func testWrongVideoTranscriptIsNeverPresentedAsRequestedVideo() async throws {
        let result = try await PageSession(transport: DescriptionHTTP(), transcriptProvider: Provider(value: transcript(videoID: "other-video"))).fetch(url)
        XCTAssertTrue(result.text.contains("another video"))
        XCTAssertFalse(result.text.contains("First caption"))
    }
    func testCancellationDoesNotFetchDescription() async throws {
        do {
            _ = try await PageSession(transport: NeverHTTP(), transcriptProvider: Provider(value: nil, failure: .cancelled)).fetch(url)
            XCTFail("Expected cancellation")
        } catch is CancellationError {} catch { XCTFail("Wrong error: \(error)") }
    }
    func testNonVideoURLDoesNotCallProvider() async throws {
        let provider = Provider(value: transcript())
        _ = try await PageSession(transport: DescriptionHTTP(), transcriptProvider: provider).fetch(URL(string: "https://example.com/")!)
        let calls = await provider.calls
        XCTAssertEqual(calls, 0)
        XCTAssertNil(VideoPageRecovery.videoID(for: URL(string: "https://notyoutube.com/watch?v=aircAruvnKk")!))
        XCTAssertNil(VideoPageRecovery.videoID(for: URL(string: "https://youtube.com/redirect?v=aircAruvnKk")!))
        XCTAssertEqual(VideoPageRecovery.videoID(for: URL(string: "https://m.youtube.com/shorts/aircAruvnKk")!), id)
    }
    private enum Failure: Error { case unavailable, cancelled }
    private actor Provider: YouTubeTranscriptProvider {
        let value: YouTubeTranscript?
        let failure: Failure?
        var calls = 0
        init(value: YouTubeTranscript?, failure: Failure? = nil) { self.value = value; self.failure = failure }
        func transcript(for videoID: String) async throws -> YouTubeTranscript? {
            calls += 1
            if failure == .cancelled { throw CancellationError() }
            if failure == .unavailable { throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Captions unavailable"] ) }
            return value
        }
    }
    private struct NeverHTTP: HTTPTransport {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            throw NSError(domain: "UnexpectedHTTP", code: 1)
        }
    }
    private struct DescriptionHTTP: HTTPTransport {
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let html = "<html><title>Video</title><script>var ytInitialPlayerResponse = {\"videoDetails\":{\"videoId\":\"aircAruvnKk\",\"title\":\"Video\",\"author\":\"Channel\",\"shortDescription\":\"Public video description\"}};</script></html>"
            return (Data(html.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/html"])!)
        }
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import XCTest
@testable import BrowserKit

final class AdditionalEngineTests: XCTestCase {
    private func request(_ query: String = "swift", range: SearchTimeRange? = nil, category: SearchCategory = .general) -> SearchRequest {
        var preferences = SearchPreferences.default(engineIDs: Set(SearchEngineCatalog.engines.map { $0.descriptor.id }))
        preferences.timeRange = range; preferences.category = category
        return SearchRequest(rawQuery: query, query: query, page: 1, preferences: preferences)
    }
    private func fixture(_ file: String) throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: file, withExtension: nil, subdirectory: "Fixtures/SearchEngines")))
    }
    func testAllFourteenProvidersAreRegisteredAndHaveUniqueBangs() {
        let engines = SearchEngineCatalog.engines
        XCTAssertEqual(engines.count, 14)
        XCTAssertEqual(Set(engines.map { $0.descriptor.shortcut }).count, 14)
        XCTAssertEqual(SearXNGClient.makeDefault().defaultEngineIDs.count, 14)
    }
    func testExplicitBangOverridesDefaultCategory() {
        let registry = EngineRegistry(engines: SearchEngineCatalog.engines)
        for (query, expected) in [("!gn swift", "google-news"), ("!ax swift", "arxiv"), ("!ov cat", "openverse")] {
            let resolution = registry.enginesForSearch(query: query, preferences: request().preferences)
            XCTAssertEqual(resolution.engines.count, 1)
            XCTAssertEqual(resolution.engines.first?.descriptor.id, expected)
        }
    }
    func testMultipleBangsSelectOnlyRequestedEngines() {
        let resolution = EngineRegistry(engines: SearchEngineCatalog.engines).enginesForSearch(query: "!g !b swift", preferences: request().preferences)
        XCTAssertEqual(Set(resolution.engines.map { $0.descriptor.shortcut }), ["g", "b"])
        XCTAssertEqual(resolution.requestQuery, "swift")
    }
    func testEngineArgumentAndInvalidSelections() throws {
        XCTAssertEqual(try SearchEngineCatalog.directedQuery("r/LocalLLaMA llama", engine: "reddit"), "!r r/LocalLLaMA llama")
        XCTAssertEqual(try SearchEngineCatalog.directedQuery("!b swift", engine: "auto"), "!b swift")
        XCTAssertThrowsError(try SearchEngineCatalog.directedQuery("!b swift", engine: "google"))
        XCTAssertThrowsError(try SearchEngineCatalog.directedQuery("swift", engine: "unknown"))
    }
    func testBingCapturedFeedReturnsActualResults() throws {
        let response = BingWebEngine().parse(data: try fixture("bing.xml"), request: request())
        XCTAssertFalse(response.results.isEmpty)
        XCTAssertTrue(response.results.allSatisfy { !$0.isGeneratedSearchLink && $0.url != nil && !$0.snippet.isEmpty })
        XCTAssertEqual(response.results.map(\.position), Array(1...response.results.count))
    }
    func testGoogleOrganicLinksUnwrapAndExcludeNavigation() throws {
        let html = #"<div class="g"><a href="/url?q=https%3A%2F%2Fswift.org%2F&amp;sa=U"><h3>Swift</h3></a><div class="VwiC3b">Official language site</div></div><a href="/search?q=other"><h3>More</h3></a>"#
        let response = try GoogleWebEngine().parse(html: html, request: request())
        XCTAssertEqual(response.results.count, 1)
        XCTAssertEqual(response.results.first?.url?.absoluteString, "https://swift.org/")
        XCTAssertEqual(response.results.first?.snippet, "Official language site")
    }
    func testGoogleChallengeDoesNotFabricateSearchResult() throws {
        let response = try GoogleWebEngine().parse(html: "<html><a href='/httpservice/retry/enablejs'>Enable JavaScript</a></html>", request: request())
        XCTAssertTrue(response.results.isEmpty)
        XCTAssertTrue(response.diagnostics.joined().contains("JavaScript"))
    }
    func testYahooRedirectUnwrapsToActualSource() throws {
        let response = try YahooWebEngine().parse(html: #"<div id="web"><div class="dd algo"><h3><a href="https://r.search.yahoo.com/abc/RU=https%3A%2F%2Fswift.org%2F/RK=2/RS=abc">Swift</a></h3><div class="compText">Language description</div></div></div>"#, request: request())
        XCTAssertEqual(response.results.first?.url?.absoluteString, "https://swift.org/")
        XCTAssertFalse(response.results.first?.isGeneratedSearchLink ?? true)
    }
    func testCapturedYahooModernHeadingLayout() throws {
        let response = try YahooWebEngine().parse(html: String(decoding: fixture("yahoo.html"), as: UTF8.self), request: request())
        XCTAssertFalse(response.results.isEmpty)
        XCTAssertTrue(response.results.allSatisfy { !($0.url?.host ?? "").hasSuffix("yahoo.com") && !$0.isGeneratedSearchLink })
        XCTAssertTrue(response.results.contains { $0.url?.host == "www.swift.org" })
    }
    func testRecencyUnsupportedIsReported() throws {
        let response = BingWebEngine().parse(data: try fixture("bing.xml"), request: request(range: .week))
        XCTAssertTrue(response.diagnostics.joined().contains("does not enforce"))
    }
    func testRedditScopesSubredditAndUsesFeedNotLoginJSON() throws {
        let url = RedditEngine().searchURL(request: request("r/LocalLLaMA llama", range: .month))
        XCTAssertEqual(url.path, "/r/LocalLLaMA/search.rss")
        let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(params.first { $0.name == "q" }?.value, "llama")
        XCTAssertEqual(params.first { $0.name == "restrict_sr" }?.value, "on")
        XCTAssertEqual(params.first { $0.name == "t" }?.value, "month")
        XCTAssertEqual(RedditEngine().searchURL(request: request("r/LocalLLaMA")).path, "/r/LocalLLaMA/top/.rss")
    }
    func testRedditCapturedPostsIncludeTextAuthorAndDate() throws {
        let response = RedditEngine().parse(data: try fixture("reddit.xml"), request: request())
        XCTAssertFalse(response.results.isEmpty)
        for result in response.results {
            XCTAssertTrue(result.url?.path.contains("/comments/") ?? false)
            XCTAssertNotNil(result.publishedAt)
            XCTAssertTrue(result.snippet.contains("/u/"))
            XCTAssertFalse(result.isGeneratedSearchLink)
        }
    }
    func testRedditStalePostsAreExcluded() {
        let xml = #"<feed><entry><title>Stale</title><link href="https://www.reddit.com/r/test/comments/abc/post/"/><published>2000-01-01T00:00:00Z</published></entry></feed>"#
        XCTAssertTrue(RedditEngine().parse(data: Data(xml.utf8), request: request(range: .week)).results.isEmpty)
    }
    func testGitHubCapturedRepositoriesAndIncompleteWarning() throws {
        let payload = try JSONDecoder().decode(GitHubEngine.Payload.self, from: fixture("github.json"))
        let response = GitHubEngine().response(payload: payload)
        XCTAssertEqual(response.results.count, 2)
        XCTAssertTrue(response.results.allSatisfy { $0.url?.host == "github.com" && !$0.isGeneratedSearchLink })
        XCTAssertTrue(response.results[0].snippet.contains("Last push:"))
        XCTAssertNil(response.results[0].publishedAt, "A push is not a publication date")
        let partial = try JSONDecoder().decode(GitHubEngine.Payload.self, from: Data(#"{"items":[],"incomplete_results":true}"#.utf8))
        XCTAssertTrue(GitHubEngine().response(payload: partial).diagnostics.joined().contains("incomplete"))
    }
    func testMastodonCapturedStatusesHaveContentAndCoverageWarning() throws {
        let statuses = try JSONDecoder().decode([MastodonEngine.Status].self, from: fixture("mastodon.json"))
        let response = MastodonEngine().response(statuses: statuses, request: request())
        XCTAssertEqual(response.results.count, 2)
        XCTAssertNotNil(response.results.first?.publishedAt)
        XCTAssertFalse(response.results[0].snippet.contains("<p>"))
        XCTAssertTrue(response.diagnostics.joined().contains("not exhaustive"))
    }
    func testLiveProviderSmoke() async throws {
        guard ProcessInfo.processInfo.environment["BROWSERKIT_LIVE_ENGINES"] == "1" else { throw XCTSkip("Opt-in network smoke") }
        let client = SearXNGClient.makeDefault()
        for (bang, query) in [("g", "swift programming"), ("b", "swift programming"), ("y", "swift programming"), ("r", "r/LocalLLaMA llama"), ("gh", "swift"), ("m", "swift"), ("ov", "cat")] {
            let response = try await client.search(rawQuery: "!\(bang) \(query)", preferences: request().preferences)
            let report: [String: Any] = ["bang": bang, "count": response.results.count, "first_url": response.results.first?.url?.absoluteString ?? "", "diagnostics": response.diagnostics]
            print("ENGINE_SMOKE " + String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
            XCTAssertTrue(response.results.allSatisfy { !$0.isGeneratedSearchLink })
            XCTAssertTrue(!response.results.isEmpty || !response.diagnostics.isEmpty, "Empty responses must explain the failure")
        }
    }
}

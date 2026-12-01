// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import XCTest
@testable import BrowserKit

final class SearchRecoveryTests: XCTestCase {
    private var request: SearchRequest {
        SearchRequest(rawQuery: "site:reddit.com r/LocalLlama", query: "site:reddit.com r/LocalLlama",
                      page: 1, preferences: .default(engineIDs: ["duckduckgo-web"]))
    }

    func testGenuineEmptySearchIsNotReportedAsRateLimit() {
        let response = DuckDuckGoWebEngine().response(
            html: "<div class=\"no-results\">No results found for <strong>site:reddit.com</strong></div>",
            request: request)
        XCTAssertTrue(response.results.isEmpty)
        XCTAssertEqual(response.diagnostics, ["DuckDuckGo Web: no matching results for this query and time filter"])
    }

    func testBotChallengeIsDistinguishedFromNoMatches() {
        let response = DuckDuckGoWebEngine().response(html: "<form action=\"/anomaly.js\"><div class=\"anomaly-modal\"></div></form>", request: request)
        XCTAssertEqual(response.diagnostics, ["DuckDuckGo Web: blocked by a bot challenge; no search results retrieved"])
    }

    func testPartialSearchKeepsCoverageWarnings() async {
        let entry = SearchResultCache.Entry(answers: [], results: [
            .init(title: "A secondary discussion", attribution: "Hacker News", urlString: "https://news.ycombinator.com/item?id=1", snippet: "Mentions Reddit")
        ], suggestions: [], diagnostics: ["DuckDuckGo Web: blocked by a bot challenge; no search results retrieved"], domains: [], createdAt: Date())
        let (text, sources) = await OllamaWebSearchService.render(entry, query: request.query, registry: CitationRegistry())
        XCTAssertEqual(sources.count, 1)
        XCTAssertTrue(text.contains("Search coverage warnings: DuckDuckGo Web: blocked"))
        XCTAssertTrue(text.contains("do not establish coverage"))
    }

    func testEmptySearchRecoveryPreservesSourceRestrictions() async {
        let entry = SearchResultCache.Entry(answers: [], results: [], suggestions: [], diagnostics: ["DuckDuckGo Web: no matching results for this query and time filter"], domains: [], createdAt: Date())
        let (text, sources) = await OllamaWebSearchService.render(entry, query: request.query, registry: CitationRegistry())
        XCTAssertTrue(sources.isEmpty)
        XCTAssertTrue(text.contains("preserving the user's source restrictions"))
        XCTAssertFalse(text.contains("possibly rate-limited"))
    }
}

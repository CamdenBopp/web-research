// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import XCTest
@testable import BrowserKit

final class SearchURLIdentityTests: XCTestCase {
    private func cleaned(_ raw: String) throws -> String {
        SearchURLIdentity.removingTrackers(from: try XCTUnwrap(URL(string: raw))).absoluteString
    }
    func testRemovesOnlyKnownTrackersCaseInsensitively() throws {
        XCTAssertEqual(try cleaned("https://example.org/article?UTM=email&utm_source=newsletter&fbclid=abc&GCLID=xyz&id=42&ref=chapter&source=archive"), "https://example.org/article?id=42&ref=chapter&source=archive")
        XCTAssertEqual(try cleaned("https://example.org/article?utm_medium=email#section"), "https://example.org/article#section")
        XCTAssertEqual(try cleaned("https://example.org/article?%75tm_campaign=email&id=42"), "https://example.org/article?id=42")
    }
    func testPreservesUnknownParametersExactEncodingDuplicatesAndOrder() throws {
        let raw = "https://example.org/search?q=A+B%20C%2fD&tag=one&tag=two&flag&empty=&UTM_source=email&token=a%2Bb%3D"
        XCTAssertEqual(try cleaned(raw), "https://example.org/search?q=A+B%20C%2fD&tag=one&tag=two&flag&empty=&token=a%2Bb%3D")
        let untouched = "https://example.org/item?id=1&source=2&ref=3&utmost=yes&utmish=yes"
        XCTAssertEqual(try cleaned(untouched), untouched)
    }
    private func collapsed(_ urls: [String]) throws -> SearchResponse {
        let request = SearchRequest(rawQuery: "test", query: "test", page: 1, preferences: .default(engineIDs: []))
        let results = try urls.enumerated().map { index, raw in
            SearchResult(title: "Page", url: try XCTUnwrap(URL(string: raw)), snippet: "Text", category: .general,
                         engineIDs: ["engine\(index)"], engineNames: ["Engine \(index)"], position: index + 1,
                         score: 0, thumbnailURL: nil, metadata: "")
        }
        var response = SearchResponse(query: "test", enginesUsed: [], results: results, answers: [], suggestions: [], diagnostics: [])
        PluginStore(plugins: [TrackerCleanupPlugin(), DuplicateCollapsePlugin()]).process(request: request, response: &response)
        return response
    }
    func testDifferentHackerNewsItemsRemainSeparate() throws {
        let response = try collapsed(["https://news.ycombinator.com/item?id=123&utm_source=email", "https://news.ycombinator.com/item?id=456"])
        XCTAssertEqual(Set(response.results.compactMap { $0.url?.absoluteString }), ["https://news.ycombinator.com/item?id=123", "https://news.ycombinator.com/item?id=456"])
    }
    func testTrackingVariantsMergeAndRetainQueryAndEngineEvidence() throws {
        let response = try collapsed(["https://example.org/article?id=123&utm_source=email", "https://example.org/article?id=123&fbclid=abc"])
        XCTAssertEqual(response.results.count, 1)
        XCTAssertEqual(response.results[0].url?.absoluteString, "https://example.org/article?id=123")
        XCTAssertEqual(response.results[0].engineIDs.count, 2)
    }
    func testCaseSensitivePathsValuesAndParameterOrderRemainDistinct() throws {
        XCTAssertEqual(try collapsed(["https://example.org/Article?id=A", "https://example.org/article?id=A", "https://example.org/Article?id=a"]).results.count, 3)
        XCTAssertEqual(try collapsed(["https://example.org/item?x=1&x=2", "https://example.org/item?x=2&x=1"]).results.count, 2)
    }
}

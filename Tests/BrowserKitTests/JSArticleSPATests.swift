// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A second realistic SPA shape: a news-article page that hydrates its prose from
/// an embedded state blob and renders an <article> on load. Prose extraction is the
/// tier's primary purpose, so this exercises the article path (distinct from the
/// dashboard/list shape in JSRealisticSPATests).
final class JSArticleSPATests: XCTestCase {
    func testArticleHydratesAndExtracts() async throws {
        let paragraphs = [
            "The city council approved the new transit plan on Thursday after a lengthy public comment period that stretched well past midnight.",
            "Under the proposal, three new rapid-bus corridors will connect the riverfront district to the western suburbs, cutting average commute times by an estimated eighteen minutes.",
            "Opponents argued the plan diverts funding from road maintenance, while supporters pointed to declining downtown parking demand and rising ridership on existing routes.",
            "Construction is expected to begin next spring, with the first corridor opening to riders within two years if the funding package clears its final vote."
        ]
        let json = "{\"headline\":\"Council approves transit overhaul\",\"author\":\"Jordan Reyes\",\"paragraphs\":[" +
            paragraphs.map { "\"\($0)\"" }.joined(separator: ",") + "]}"
        let html = """
        <html><head><title>News</title></head><body>
          <article id="story"><p>Loading article…</p></article>
          <script id="state" type="application/json">\(json)</script>
          <script>
            function hydrate() {
              const data = JSON.parse(document.getElementById('state').textContent);
              const body = data.paragraphs.map(p => `<p>${p}</p>`).join('');
              document.getElementById('story').innerHTML =
                `<h1>${data.headline}</h1><p class="byline">By ${data.author}</p>${body}`;
            }
            document.addEventListener('DOMContentLoaded', hydrate);
          </script>
        </body></html>
        """
        let url = URL(string: "https://news.example/story/transit")!
        let reader = PageReader(transport: StubTransport(routes: ["/story/transit": (200, html)]))
        let (page, _) = try await reader.page(for: url)

        XCTAssertFalse(page.text.contains("Loading article…"), page.text.prefix(400).description)
        // (The extractor uses the document <title> as the heading and drops the
        // in-body <h1>, so assert on the rendered prose, not the headline.)
        XCTAssertTrue(page.text.contains("rapid-bus corridors"), page.text.prefix(800).description)
        XCTAssertTrue(page.text.contains("Construction is expected to begin next spring"), page.text.prefix(1200).description)
        XCTAssertTrue(page.text.contains("Jordan Reyes"), page.text.prefix(600).description)
        XCTAssertTrue(page.text.contains("+jsdom"), page.text.prefix(300).description)
    }
}

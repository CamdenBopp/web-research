// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The mission end-to-end: a thin preact SPA shell (empty container + scripts)
/// goes through the whole PageReader chain, the JS tier runs the real preact
/// runtime, preact renders the article, and the extractor pulls substantial prose
/// with a `+jsdom` provenance. This is the article-extraction path the tier exists
/// for, driven by a mainstream framework rather than hand-written DOM calls.
final class JSPreactPipelineTests: XCTestCase {
    func testPreactArticleRendersAndExtracts() async throws {
        let preact = try String(
            contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/preact.min", withExtension: "js")
                ?? Bundle.module.url(forResource: "preact.min", withExtension: "js")),
            encoding: .utf8)
        let paragraphs = [
            "The harbor authority unveiled its dredging plan on Tuesday, ending months of speculation about the future of the aging container terminal.",
            "The project will deepen the main channel by four meters, allowing the newest class of cargo ships to dock at full capacity for the first time.",
            "Environmental groups have asked for a longer review of the sediment disposal sites, while shipping firms warn that further delay will push traffic to rival ports.",
            "Dredging is scheduled to start after the winter storm season, with the deeper channel expected to open to large vessels within about eighteen months."
        ]
        let json = "{\"headline\":\"Harbor authority approves channel dredging\",\"author\":\"Sam Okafor\",\"paragraphs\":[" +
            paragraphs.map { "\"\($0)\"" }.joined(separator: ",") + "]}"
        let app = """
        var h = self.preact.h;
        var data = JSON.parse(document.getElementById('state').textContent);
        function Article(props) {
          return h('article', { id: 'story' },
            h('h1', null, props.headline),
            h('p', { class: 'byline' }, 'By ' + props.author),
            props.paragraphs.map(function(p) { return h('p', null, p); })
          );
        }
        self.preact.render(h(Article, data), document.getElementById('app'));
        """
        let html = """
        <html><head><title>Harbor news</title></head><body>
          <div id="app"><p>Loading…</p></div>
          <script id="state" type="application/json">\(json)</script>
          <script>\(preact)</script>
          <script>\(app)</script>
        </body></html>
        """
        let url = URL(string: "https://harbor.example/news/dredging")!
        let reader = PageReader(transport: StubTransport(routes: ["/news/dredging": (200, html)]))
        let (page, _) = try await reader.page(for: url)

        XCTAssertFalse(page.text.contains("Loading…"), page.text.prefix(400).description)
        XCTAssertTrue(page.text.contains("deepen the main channel by four meters"), page.text.prefix(1000).description)
        XCTAssertTrue(page.text.contains("push traffic to rival ports"), page.text.prefix(1400).description)
        XCTAssertTrue(page.text.contains("Sam Okafor"), page.text.prefix(600).description)
        XCTAssertTrue(page.text.contains("+jsdom"), page.text.prefix(300).description)
    }
}

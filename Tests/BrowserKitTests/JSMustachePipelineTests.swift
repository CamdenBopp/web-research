// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Mustache.js — a mainstream templating library — renders end-to-end and its
/// output extracts as substantial prose through the whole PageReader chain. It is
/// the purest bootstrap-tier shape (a template compiled to an HTML string, dropped
/// in via innerHTML), and it exercised a stack of general stdlib fixes: a `RegExp`
/// value, bare-global fallback to window properties, `match().index`, JS replacement
/// patterns in `replace`, and `Object.prototype` methods on plain objects.
/// (mustache.min.js v4.2.0, MIT.)
final class JSMustachePipelineTests: XCTestCase {
    private func mustache() throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/mustache.min", withExtension: "js")
            ?? Bundle.module.url(forResource: "mustache.min", withExtension: "js")), encoding: .utf8)
    }

    func testMustacheRendersDirectly() async throws {
        let app = """
        var tmpl = '<article><h1>{{title}}</h1><ul>{{#items}}<li>{{name}}</li>{{/items}}</ul></article>';
        document.getElementById('app').innerHTML = Mustache.render(tmpl, { title: 'Mustache renders', items: [{ name: 'one' }, { name: 'two' }, { name: 'three' }] });
        """
        let html = "<html><body><div id=\"app\"></div><script>\(try mustache())</script><script>\(app)</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<article><h1>Mustache renders</h1><ul><li>one</li><li>two</li><li>three</li></ul></article>"), r.html)
    }

    func testMustacheArticleExtractsThroughPipeline() async throws {
        let paragraphs = [
            "The ferry service will add two late-night sailings on weekends starting next month, the port authority said on Wednesday.",
            "Ridership on the crossing has climbed by nearly a third since the new terminal opened, straining the current timetable.",
            "Officials said the extra runs are a trial that will continue only if fare revenue covers the added crew and fuel cost."
        ]
        let items = paragraphs.map { "{ \"text\": \"\($0)\" }" }.joined(separator: ", ")
        let app = """
        var data = { headline: 'Ferry adds late-night weekend sailings', byline: 'Robin Vale', paras: [\(items)] };
        var tmpl = '<article id="story"><h1>{{headline}}</h1><p class="byline">By {{byline}}</p>{{#paras}}<p>{{text}}</p>{{/paras}}</article>';
        document.getElementById('app').innerHTML = Mustache.render(tmpl, data);
        """
        let html = "<html><head><title>Ferry news</title></head><body><div id=\"app\"></div><script>\(try mustache())</script><script>\(app)</script></body></html>"
        let url = URL(string: "https://ferry.example/news/late-sailings")!
        let reader = PageReader(transport: StubTransport(routes: ["/news/late-sailings": (200, html)]))
        let (page, _) = try await reader.page(for: url)

        XCTAssertTrue(page.text.contains("straining the current timetable"), page.text.prefix(1000).description)
        XCTAssertTrue(page.text.contains("fare revenue covers the added crew"), page.text.prefix(1400).description)
        XCTAssertTrue(page.text.contains("Robin Vale"), page.text.prefix(600).description)
        XCTAssertTrue(page.text.contains("+jsdom"), page.text.prefix(300).description)
    }
}

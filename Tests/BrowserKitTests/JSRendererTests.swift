// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Stage 3: run scripts against the minimal DOM and confirm the *serialized*
/// result carries the content those scripts built — the whole point of the tier.
final class JSRendererTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!

    private func render(_ html: String, transport: (any HTTPTransport)? = nil) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: transport, limits: .default)
    }

    func testSetsDocumentTitle() async throws {
        let result = await render("<html><head><title>old</title></head><body><script>document.title = 'Set By JS';</script></body></html>")
        XCTAssertTrue(result.html.contains("<title>Set By JS</title>"), result.html)
    }

    func testInnerHTMLTemplating() async throws {
        let html = """
        <html><body>
        <div id="app"></div>
        <script>
            document.getElementById('app').innerHTML = '<h1>Hello World</h1><p>This is body text rendered entirely by JavaScript.</p>';
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Hello World"), result.html)
        XCTAssertTrue(result.html.contains("rendered entirely by JavaScript"))
    }

    func testJSONToDOMListRender() async throws {
        let html = """
        <html><body>
        <ul id="list"></ul>
        <script>
            const items = [{ name: 'Alpha' }, { name: 'Beta' }, { name: 'Gamma' }];
            const list = document.getElementById('list');
            for (const item of items) {
                const li = document.createElement('li');
                li.textContent = item.name;
                list.appendChild(li);
            }
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("<li>Alpha</li>"), result.html)
        XCTAssertTrue(result.html.contains("<li>Beta</li>"))
        XCTAssertTrue(result.html.contains("<li>Gamma</li>"))
    }

    func testHydrateFromInitialState() async throws {
        // The classic SPA pattern: state serialized into the shell, hydrated by JS.
        let html = """
        <html><head>
        <script>window.__INITIAL_STATE__ = { article: { title: "Breaking", body: "<p>The full article body lives only in the embedded state object.</p>" } };</script>
        </head><body>
        <article id="content"></article>
        <script>
            const state = window.__INITIAL_STATE__;
            document.title = state.article.title;
            document.getElementById('content').innerHTML = state.article.body;
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("<title>Breaking</title>"), result.html)
        XCTAssertTrue(result.html.contains("full article body lives only in the embedded state"))
    }

    func testDocumentWrite() async throws {
        let result = await render("<html><body><script>document.write('<p>Written into the document.</p>');</script></body></html>")
        XCTAssertTrue(result.html.contains("Written into the document."), result.html)
    }

    func testQuerySelectorAndClassList() async throws {
        let html = """
        <html><body>
        <div class="card"><span class="label">x</span></div>
        <script>
            const label = document.querySelector('.card .label');
            label.textContent = 'rendered label';
            label.classList.add('active');
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("rendered label"), result.html)
        XCTAssertTrue(result.html.contains("active"))
    }

    func testDOMContentLoadedFires() async throws {
        let html = """
        <html><body><div id="app"></div>
        <script>
            document.addEventListener('DOMContentLoaded', function () {
                document.getElementById('app').textContent = 'loaded via DOMContentLoaded';
            });
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("loaded via DOMContentLoaded"), result.html)
    }

    func testFetchThenRender() async throws {
        let transport = StubTransport(routes: [
            "/api/article": (200, #"{"title":"Fetched Title","body":"<p>Body fetched over the network then rendered.</p>"}"#)
        ])
        let html = """
        <html><body><div id="app"></div>
        <script>
            fetch('/api/article')
                .then(function (r) { return r.json(); })
                .then(function (data) {
                    document.title = data.title;
                    document.getElementById('app').innerHTML = data.body;
                });
        </script>
        </body></html>
        """
        let result = await render(html, transport: transport)
        XCTAssertTrue(result.html.contains("<title>Fetched Title</title>"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Body fetched over the network then rendered"))
    }

    func testUnsupportedScriptFailsLoudButPageProceeds() async throws {
        // An ES-module import can't be parsed; that script is skipped with a
        // diagnostic while the following inline script still renders.
        let html = """
        <html><body><div id="app"></div>
        <script type="module">import { thing } from './thing.js'; thing();</script>
        <script>document.getElementById('app').textContent = 'the other script still ran';</script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("the other script still ran"), result.html)
        XCTAssertFalse(result.diagnostics.isEmpty)
    }

    func testRuntimeThrowIsContained() async throws {
        let html = """
        <html><body><div id="app"></div>
        <script>throw new Error('kaboom');</script>
        <script>document.getElementById('app').textContent = 'survived the throw';</script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("survived the throw"), result.html)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("kaboom") })
    }

    func testCrossSiteScriptIsSkipped() async throws {
        // A cross-origin CDN bundle is not fetched (and couldn't run anyway).
        let html = """
        <html><body><div id="app">shell</div>
        <script src="https://cdn.othersite.com/react.min.js"></script>
        </body></html>
        """
        let result = await render(html, transport: StubTransport(routes: [:]))
        XCTAssertTrue(result.scriptsSkipped >= 1)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("othersite.com") || $0.contains("external script") })
    }
}

/// A deterministic transport for renderer tests: routes request paths to canned
/// (status, body) responses. Unknown paths 404.
struct StubTransport: HTTPTransport {
    let routes: [String: (Int, String)]
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.com/")!
        let (status, body) = routes[url.path] ?? (404, "")
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Stage 5: a measured, reproducible before→after scoreboard for the JS-free
/// render tier. Each fixture is scored by the *real* extractor: "before" is the
/// static chain on the raw shell, "after" is the chain on the serialized result
/// of running the page's scripts. Bootstrap patterns should flip thin→substantial;
/// the honest-gap patterns (cross-site framework bundles, web components) should
/// stay thin. The printed scoreboard is the answer to "how many SPAs".
final class JSDOMCoverageTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!

    private struct Fixture {
        let name: String
        /// True when the tier is expected to rescue content the static chain missed.
        let expectRescue: Bool
        var transport: (any HTTPTransport)? = nil
        let html: String
    }

    /// A body long enough to clear the ~200-char substantial-content threshold, but
    /// deliberately NOT parked in any server-serialized blob PayloadRecovery scans —
    /// it exists only after the script builds the DOM.
    private let body = "This paragraph of genuine article text gets assembled at runtime by the page script and never appears verbatim inside the served HTML shell, so only executing that script actually recovers the readable content for a reader. It runs comfortably past the substantial-content threshold the extractor applies."

    private func fixtures() -> [Fixture] {
        [
            Fixture(name: "innerHTML from string", expectRescue: true, html: """
            <html><head><title>Shell</title></head><body><div id=root></div>
            <script>document.getElementById('root').innerHTML = '<article><h1>Headline</h1><p>' + \(quoted(body)) + '</p></article>';</script>
            </body></html>
            """),

            Fixture(name: "createElement loop", expectRescue: true, html: """
            <html><body><main id=app></main>
            <script>
              var parts = [\(quoted(body)), 'Second paragraph adds still more body text so the article is unmistakably substantial.'];
              var app = document.getElementById('app');
              for (var i = 0; i < parts.length; i++) { var p = document.createElement('p'); p.textContent = parts[i]; app.appendChild(p); }
            </script></body></html>
            """),

            Fixture(name: "document.write", expectRescue: true, html: """
            <html><body><script>document.write('<article><p>' + \(quoted(body)) + '</p></article>');</script></body></html>
            """),

            Fixture(name: "DOMContentLoaded hydrate", expectRescue: true, html: """
            <html><body><div id=root></div>
            <script>document.addEventListener('DOMContentLoaded', function () { document.getElementById('root').innerHTML = '<p>' + \(quoted(body)) + '</p>'; });</script>
            </body></html>
            """),

            Fixture(name: "hydrate from app data global", expectRescue: true, html: """
            <html><head>
            <script>window.__APP_DATA__ = { post: { title: 'Live Post', paragraphs: [\(quoted(body)), 'A second runtime paragraph.'] } };</script>
            </head><body><section id=post></section>
            <script>
              var data = window.__APP_DATA__.post;
              var html = '<h1>' + data.title + '</h1>';
              data.paragraphs.forEach(function (t) { html += '<p>' + t + '</p>'; });
              document.getElementById('post').innerHTML = html;
            </script></body></html>
            """),

            Fixture(name: "template + classList", expectRescue: true, html: """
            <html><body><ul id=list></ul>
            <script>
              var items = ['First row of list content that is on its own already fairly long and descriptive.', 'Second row of list content that similarly carries a real sentence of information here.', 'Third row of list content rounding out a list that clearly holds substantial readable text.'];
              var list = document.getElementById('list');
              items.map(function (t) { var li = document.createElement('li'); li.textContent = t; li.classList.add('row'); return li; }).forEach(function (li) { list.appendChild(li); });
            </script></body></html>
            """),

            Fixture(name: "fetch then render", expectRescue: true, transport: StubTransport(routes: [
                "/api": (200, #"{"body":"Body text delivered by a same-site JSON endpoint and injected into the page only after the fetch promise resolves, which the static extractor could never see because it lives behind a network call rather than in the served HTML. This sentence pads it comfortably past the substantial-content threshold."}"#)
            ]), html: """
            <html><body><div id=root></div>
            <script>fetch('/api').then(function (r) { return r.json(); }).then(function (d) { document.getElementById('root').innerHTML = '<article><p>' + d.body + '</p></article>'; });</script>
            </body></html>
            """),

            Fixture(name: "destructuring + hydrate", expectRescue: true, html: """
            <html><head><script>window.__APP__ = { article: { title: 'Destructured', paragraphs: [\(quoted(body))] } };</script></head>
            <body><section id=post></section>
            <script>
              const { article } = window.__APP__;
              const { title, paragraphs } = article;
              const [lead] = paragraphs;
              document.getElementById('post').innerHTML = '<h1>' + title + '</h1><p>' + lead + '</p>';
            </script></body></html>
            """),

            Fixture(name: "web component (light DOM)", expectRescue: true, html: """
            <html><body><x-article data-title="Component Headline"></x-article>
            <script>
              class XArticle extends HTMLElement {
                connectedCallback() {
                  this.innerHTML = '<article><h1>' + this.getAttribute('data-title') + '</h1><p>' + \(quoted(body)) + '</p></article>';
                }
              }
              customElements.define('x-article', XArticle);
            </script></body></html>
            """),

            Fixture(name: "web component (shadow DOM)", expectRescue: true, html: """
            <html><body><x-post></x-post>
            <script>
              class XPost extends HTMLElement {
                connectedCallback() {
                  const root = this.attachShadow({ mode: 'open' });
                  root.innerHTML = '<article><h2>Shadow Post</h2><p>' + \(quoted(body)) + '</p></article>';
                }
              }
              customElements.define('x-post', XPost);
            </script></body></html>
            """),

            // --- Honest gaps: the tier should NOT rescue these ---

            Fixture(name: "cross-site framework bundle", expectRescue: false, transport: StubTransport(routes: [:]), html: """
            <html><head><title>App</title></head><body><div id=root></div>
            <script src="https://cdn.othersite.com/framework.min.js"></script></body></html>
            """),

            Fixture(name: "empty shell, no scripts", expectRescue: false, html: """
            <html><head><title>App</title></head><body><div id=root></div></body></html>
            """),

            Fixture(name: "ES module (same-site import)", expectRescue: true, transport: StubTransport(routes: [
                "/app.js": (200, "export function render(el) { el.innerHTML = '<article><h1>Module App</h1><p>' + \(quoted(body)) + '</p></article>'; }")
            ]), html: """
            <html><body><div id=root></div>
            <script type="module">import { render } from '/app.js'; render(document.getElementById('root'));</script>
            </body></html>
            """),

            Fixture(name: "framework-only module (bare imports)", expectRescue: false, transport: StubTransport(routes: [:]), html: """
            <html><body><div id=root></div>
            <script type="module">
              import React from 'react';
              import { createRoot } from 'react-dom/client';
              createRoot(document.getElementById('root')).render(React.createElement('h1', null, 'App'));
            </script></body></html>
            """),
        ]
    }

    private func quoted(_ text: String) -> String { "'\(text)'" }

    func testCoverageScoreboard() async throws {
        let all = fixtures()
        var rescued = 0
        var rescueExpected = 0
        var gapsHeld = 0
        var gapsExpected = 0
        var lines: [String] = []

        for fixture in all {
            let before = PageReader.extractHTMLDocument(html: fixture.html, url: base)
            let render = await JSRenderer.render(html: fixture.html, url: base,
                                                 transport: fixture.transport ?? StubTransport(routes: [:]),
                                                 limits: .default)
            let after = PageReader.extractHTMLDocument(html: render.html, url: base)
            let didRescue = before.isThin && !after.isThin

            let mark: String
            if fixture.expectRescue {
                rescueExpected += 1
                if didRescue { rescued += 1; mark = "✓ rescued" } else { mark = "✗ MISSED" }
            } else {
                gapsExpected += 1
                if after.isThin { gapsHeld += 1; mark = "· stayed thin (honest)" } else { mark = "? unexpectedly non-thin" }
            }
            lines.append(String(format: "  %-32@  before:%@ after:%@  %@",
                                fixture.name as NSString,
                                before.isThin ? "thin" : "ok  ",
                                after.isThin ? "thin" : "ok  ",
                                mark))
        }

        print("\n=== JS-free render tier — coverage scoreboard ===")
        print(lines.joined(separator: "\n"))
        print(String(format: "\nBootstrap SPAs rescued: %d/%d    Honest gaps held thin: %d/%d\n",
                     rescued, rescueExpected, gapsHeld, gapsExpected))

        // Lock the result in as a regression gate.
        XCTAssertEqual(rescued, rescueExpected, "a bootstrap pattern regressed")
        XCTAssertEqual(gapsHeld, gapsExpected, "a known-gap pattern was wrongly claimed as rescued")
    }
}

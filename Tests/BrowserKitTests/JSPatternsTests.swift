// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// More realistic first-party render patterns as integration coverage: hash
/// routing, fetch error handling, querySelectorAll().forEach mutation, and a
/// reduce-based group-by render.
final class JSPatternsTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String, transport: (any HTTPTransport)? = nil) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: transport, limits: .default)
    }

    func testHashRouteInitialRender() async throws {
        let url = URL(string: "https://example.com/app#/articles")!
        let html = """
        <html><body><main id="view"></main>
        <script>
            const routes = {
                '/home': 'Welcome to the reader home view with a paragraph long enough to read as content.',
                '/articles': 'The articles route rendered its list view from the location hash on first paint, which is a common first-party SPA bootstrap.'
            };
            const path = (location.hash || '#/home').slice(1);
            document.getElementById('view').innerHTML = '<article><p>' + (routes[path] || 'Not found') + '</p></article>';
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: url, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("articles route rendered its list view"), result.html)
    }

    func testFetchErrorFallbackRenders() async throws {
        let transport = StubTransport(routes: ["/api/missing": (404, "not found")])
        let html = """
        <html><body><main id="app">Loading…</main>
        <script>
            async function load() {
                try {
                    const res = await fetch('/api/missing');
                    if (!res.ok) throw new Error('HTTP ' + res.status);
                    const data = await res.json();
                    document.getElementById('app').textContent = data.title;
                } catch (e) {
                    document.getElementById('app').innerHTML =
                        '<article><p>Could not load the story (' + e.message + '), showing a graceful fallback message that is long enough to count.</p></article>';
                }
            }
            load();
        </script></body></html>
        """
        let result = await render(html, transport: transport)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Could not load the story (HTTP 404)"), result.html)
        XCTAssertFalse(result.html.contains("Loading…"))
    }

    func testQuerySelectorAllForEachMutation() async throws {
        let html = """
        <html><body>
        <ul><li class="row" data-name="First item body text here for reading purposes and length.">?</li>
            <li class="row" data-name="Second item body text here for reading purposes and length.">?</li>
            <li class="row" data-name="Third item body text here for reading purposes and length.">?</li></ul>
        <script>
            document.querySelectorAll('li.row').forEach((el, i) => {
                el.textContent = (i + 1) + '. ' + el.getAttribute('data-name');
            });
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("1. First item body text"), result.html)
        XCTAssertTrue(result.html.contains("3. Third item body text"))
    }

    func testReduceGroupByRender() async throws {
        let html = """
        <html><body><section id="out"></section>
        <script>
            const posts = [
                { cat: 'Tech', title: 'A' }, { cat: 'Life', title: 'B' },
                { cat: 'Tech', title: 'C' }, { cat: 'Life', title: 'D' }, { cat: 'Tech', title: 'E' }
            ];
            const groups = posts.reduce((acc, p) => {
                (acc[p.cat] = acc[p.cat] || []).push(p.title);
                return acc;
            }, {});
            const html = Object.keys(groups).sort().map(cat =>
                `<section><h2>${cat}</h2><p>${groups[cat].join(', ')}</p></section>`
            ).join('');
            document.getElementById('out').innerHTML = html;
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("<h2>Life</h2>") && result.html.contains("B, D"), result.html)
        XCTAssertTrue(result.html.contains("<h2>Tech</h2>") && result.html.contains("A, C, E"))
    }
}

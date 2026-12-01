// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// An integration check: a realistic first-party SPA controller that leans on the
/// whole stack at once — async/await + fetch, a class, Map dedupe, for-of with
/// destructuring, Intl date formatting, array methods, template strings, and DOM
/// building. If the rendered article survives extraction, the tier holds together.
final class JSKitchenSinkTests: XCTestCase {
    func testRealisticBlogIndexRenders() async throws {
        let json = """
        {"posts":[
          {"id":"a","title":"Understanding extraction pipelines","published":"2026-02-01T00:00:00Z","tags":["eng","web"],"summary":"How a reader pulls the article out of the page."},
          {"id":"a","title":"Understanding extraction pipelines","published":"2026-02-01T00:00:00Z","tags":["eng"],"summary":"duplicate that must be deduped away"},
          {"id":"b","title":"A field guide to server-driven UI","published":"2026-03-15T00:00:00Z","tags":["ui"],"summary":"When the server sends the shape and the client draws it."},
          {"id":"c","title":"Draft that should be filtered out","published":"2026-04-01T00:00:00Z","tags":["draft"],"summary":"not published to readers"}
        ]}
        """
        let transport = StubTransport(routes: ["/api/posts": (200, json)])
        let html = """
        <html><head><title>Blog</title></head><body><main id=app>Loading…</main>
        <script type="module">
            const fmt = new Intl.DateTimeFormat('en-US', { dateStyle: 'medium' });

            class BlogIndex {
                constructor(mount) { this.mount = mount; }
                async load(url) {
                    const { posts } = await (await fetch(url)).json();
                    const visible = posts.filter(p => !p.tags.includes('draft'));
                    const byId = new Map();
                    for (const post of visible) { if (!byId.has(post.id)) byId.set(post.id, post); }
                    const ordered = [...byId.values()].sort((a, b) => a.title.localeCompare(b.title));
                    this.render(ordered);
                }
                render(posts) {
                    const items = posts.map(({ title, published, summary }) => {
                        const when = fmt.format(new Date(published));
                        return `<article><h2>${title}</h2><time>${when}</time><p>${summary}</p></article>`;
                    });
                    this.mount.innerHTML = items.join('\\n');
                }
            }

            new BlogIndex(document.getElementById('app')).load('/api/posts');
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://blog.example/")!,
                                             transport: transport, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "unexpected diagnostics: \(result.diagnostics)")
        // Both real posts rendered…
        XCTAssertTrue(result.html.contains("Understanding extraction pipelines"), result.html)
        XCTAssertTrue(result.html.contains("A field guide to server-driven UI"))
        // …the duplicate collapsed (title appears once)…
        let occurrences = result.html.components(separatedBy: "Understanding extraction pipelines").count - 1
        XCTAssertEqual(occurrences, 1, "duplicate not deduped")
        // …the draft filtered out…
        XCTAssertFalse(result.html.contains("filtered out"))
        // …and the loading placeholder is gone.
        XCTAssertFalse(result.html.contains("Loading…"))
    }

    /// A fire-and-forget async function that throws produces a rejected promise
    /// nobody handles. That used to fail silently; now it surfaces as a diagnostic.
    func testUnhandledRejectionSurfaces() async throws {
        let html = """
        <html><body>
        <script>
            async function boot() { throw new Error('boot failed'); }
            boot();
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("unhandled promise rejection") && $0.contains("boot failed") },
                      "expected an unhandled-rejection diagnostic, got: \(result.diagnostics)")
    }

    /// The same rejection, but handled with `.catch`, must NOT be reported.
    func testHandledRejectionIsQuiet() async throws {
        let html = """
        <html><body>
        <script>
            async function boot() { throw new Error('handled'); }
            boot().catch(() => { document.body.setAttribute('data-caught', 'yes'); });
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!,
                                             transport: nil, limits: .default)
        XCTAssertFalse(result.diagnostics.contains { $0.contains("unhandled promise rejection") },
                       "a caught rejection should be quiet, got: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-caught="yes""#), result.html)
    }
}

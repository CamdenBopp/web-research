// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 8: async class methods (return a Promise, so `.then` works, not only
/// `await`) and class-method parameter patterns (destructuring/default/rest).
final class JSClassMethodTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String, transport: (any HTTPTransport)? = nil) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: transport, limits: .default)
    }

    func testAsyncClassMethodReturnsPromise() async throws {
        let html = """
        <html><body>
        <script>
            class Loader {
                async title() { return await Promise.resolve('Async Class Title'); }
            }
            new Loader().title().then(t => document.body.setAttribute('data-t', t));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-t="Async Class Title""#), "\(result.html)\n\(result.diagnostics)")
    }

    func testClassMethodParameterPatterns() async throws {
        let html = """
        <html><body>
        <script>
            class Formatter {
                join({ sep = '-' } = {}, ...parts) { return parts.join(sep); }
            }
            const f = new Formatter();
            document.body.setAttribute('data-j', f.join({ sep: '/' }, 'a', 'b', 'c'));
            document.body.setAttribute('data-d', f.join({}, 'x', 'y'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-j="a/b/c""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-d="x-y""#))
    }

    func testAsyncClassMethodRendersFetchedContent() async throws {
        let transport = StubTransport(routes: ["/api/story": (200, #"{"headline":"Rendered by a class","paragraph":"A view class fetched this JSON in an async method and injected the result, the kind of small hand-written controller that first-party pages use to hydrate a container after load."}"#)])
        let html = """
        <html><body><section id=view></section>
        <script>
            class StoryView {
                constructor(mount) { this.mount = mount; }
                async load(url) {
                    const data = await (await fetch(url)).json();
                    this.mount.innerHTML = '<article><h1>' + data.headline + '</h1><p>' + data.paragraph + '</p></article>';
                }
            }
            new StoryView(document.getElementById('view')).load('/api/story');
        </script></body></html>
        """
        let result = await render(html, transport: transport)
        XCTAssertTrue(result.html.contains("Rendered by a class"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("hydrate a container after load"))
    }
}

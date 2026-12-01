// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 2: destructuring, default/rest params, getters/setters, class
/// inheritance (extends/super), and custom elements (web components, incl. shadow
/// DOM) — the parse-skips and the shreddit-class gap the earlier scoreboard flagged.
final class JSClassesTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testObjectAndArrayDestructuring() async throws {
        let html = """
        <html><head><script>window.__DATA__ = { title: 'Destructured Title', items: ['first item text', 'second'] };</script></head>
        <body><div id=out></div>
        <script>
            const { title, items } = window.__DATA__;
            const [first] = items;
            document.getElementById('out').innerHTML = '<article><h1>' + title + '</h1><p>' + first + ' — a paragraph long enough to be counted as real content by the extractor.</p></article>';
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Destructured Title"), result.html)
        XCTAssertTrue(result.html.contains("first item text"))
    }

    func testDefaultAndRestParameters() async throws {
        let html = """
        <html><body><div id=out></div>
        <script>
            function summary(title = 'Untitled', ...tags) {
                return title + ' [' + tags.length + ' tags]';
            }
            document.getElementById('out').setAttribute('data-a', summary());
            document.getElementById('out').setAttribute('data-b', summary('Post', 'x', 'y', 'z'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-a="Untitled [0 tags]""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-b="Post [3 tags]""#))
    }

    func testObjectGetter() async throws {
        let html = """
        <html><body><div id=out></div>
        <script>
            const model = { _count: 20, get doubled() { return this._count * 2; } };
            document.getElementById('out').setAttribute('data-n', String(model.doubled));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-n="40""#), result.html)
    }

    func testClassGetterAndInheritance() async throws {
        let html = """
        <html><body><div id=out></div>
        <script>
            class Base { constructor(v) { this.v = v; } describe() { return 'v=' + this.v; } }
            class Derived extends Base {
                constructor(v) { super(v * 10); this.extra = 'x'; }
                get label() { return this.describe() + ':' + this.extra; }
            }
            const d = new Derived(4);
            document.getElementById('out').setAttribute('data-label', d.label);
        </script></body></html>
        """
        let result = await render(html)
        // super(4*10) sets v=40; inherited describe() -> "v=40"; own getter appends ":x".
        XCTAssertTrue(result.html.contains(#"data-label="v=40:x""#), result.html)
    }

    func testCustomElementConnectedCallbackRenders() async throws {
        let html = """
        <html><body>
        <x-card data-title="Card Headline"></x-card>
        <script>
            class XCard extends HTMLElement {
                connectedCallback() {
                    this.innerHTML = '<article><h1>' + this.getAttribute('data-title') + '</h1><p>Body content rendered by a custom element connectedCallback, well past the threshold.</p></article>';
                }
            }
            customElements.define('x-card', XCard);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Card Headline"), result.html)
        XCTAssertTrue(result.html.contains("rendered by a custom element connectedCallback"))
    }

    func testWebComponentShadowDOMIsExtractable() async throws {
        let html = """
        <html><body>
        <x-panel></x-panel>
        <script>
            class XPanel extends HTMLElement {
                connectedCallback() {
                    const root = this.attachShadow({ mode: 'open' });
                    root.innerHTML = '<section><h2>Shadow Heading</h2><p>Content rendered into a shadow root, which extraction still reaches in this tier.</p></section>';
                }
            }
            customElements.define('x-panel', XPanel);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Shadow Heading"), result.html)
        XCTAssertTrue(result.html.contains("Content rendered into a shadow root"))
    }
}

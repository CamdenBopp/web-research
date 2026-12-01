// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Integration: component-based first-party rendering — a custom element that, on
/// upgrade, clones a <template>, fills it via querySelector, and appends it. This
/// is how a lot of vanilla component code puts content on the page.
final class JSComponentRenderTests: XCTestCase {
    func testCustomElementTemplateRender() async throws {
        let body1 = String(repeating: "The first card's body is long enough to read as real content once the component upgrades and fills the cloned template. ", count: 2)
        let body2 = String(repeating: "The second card carries its own distinct body so we can confirm every instance upgrades independently and appends its panel. ", count: 2)
        let html = """
        <html><head><title>Cards</title></head><body>
        <template id="card-tpl"><div class="card"><h3></h3><p></p></div></template>
        <article-card data-title="Card One" data-body="\(body1)"></article-card>
        <article-card data-title="Card Two" data-body="\(body2)"></article-card>
        <script>
            class ArticleCard extends HTMLElement {
                connectedCallback() {
                    const fragment = document.getElementById('card-tpl').content.cloneNode(true);
                    fragment.querySelector('h3').textContent = this.getAttribute('data-title');
                    fragment.querySelector('p').textContent = this.getAttribute('data-body');
                    this.appendChild(fragment);
                }
            }
            customElements.define('article-card', ArticleCard);
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://cards.example/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "unexpected diagnostics: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Card One"), result.html)
        XCTAssertTrue(result.html.contains("Card Two"))
        XCTAssertTrue(result.html.contains("first card's body is long enough"))
        XCTAssertTrue(result.html.contains("second card carries its own distinct body"))
    }

    /// Event-driven rendering: build a list, then a dispatched custom event fills it.
    func testEventDrivenRender() async throws {
        let html = """
        <html><body><section id="feed"></section>
        <script>
            const feed = document.getElementById('feed');
            document.addEventListener('feed:ready', (e) => {
                for (const item of e.detail.items) {
                    const article = document.createElement('article');
                    article.innerHTML = '<h2>' + item.title + '</h2><p>' + item.text + '</p>';
                    feed.appendChild(article);
                }
            });
            document.dispatchEvent(new CustomEvent('feed:ready', { detail: { items: [
                { title: 'Dispatched One', text: 'Body of the first dispatched article, long enough to survive extraction as genuine readable content on the page.' },
                { title: 'Dispatched Two', text: 'Body of the second dispatched article, also comfortably past the threshold for a real paragraph of text.' }
            ] } }));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://feed.example/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "unexpected diagnostics: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Dispatched One"), result.html)
        XCTAssertTrue(result.html.contains("Dispatched Two"))
    }
}

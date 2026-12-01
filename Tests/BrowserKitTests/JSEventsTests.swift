// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 1: a working event system, observers, and JS-hidden reflection. Content
/// that appears only after an event fires, a click, an intersection callback, or
/// a window custom-event now renders; JS-hidden elements are marked so the
/// extractor drops them.
final class JSEventsTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testDispatchedCustomEventRenders() async throws {
        let html = """
        <html><body><div id=app></div>
        <script>
            document.getElementById('app').addEventListener('render', function (e) {
                this.innerHTML = '<p>' + e.detail.text + '</p>';
            });
            document.getElementById('app').dispatchEvent(new CustomEvent('render', { detail: { text: 'rendered from a custom event' } }));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("rendered from a custom event"), result.html)
    }

    func testEventBubblesToAncestorWithDelegation() async throws {
        let html = """
        <html><body><ul id=list><li id=item>x</li></ul>
        <script>
            document.getElementById('list').addEventListener('click', function (e) {
                e.target.textContent = 'clicked via delegation';
            });
            document.getElementById('item').click();
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("clicked via delegation"), result.html)
    }

    func testWindowCustomEvent() async throws {
        let html = """
        <html><body><div id=app></div>
        <script>
            window.addEventListener('app:ready', function () {
                document.getElementById('app').innerHTML = '<article><p>Rendered when the app-ready event fired on window.</p></article>';
            });
            window.dispatchEvent(new CustomEvent('app:ready'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Rendered when the app-ready event fired on window"), result.html)
    }

    func testIntersectionObserverRendersLazyContent() async throws {
        let html = """
        <html><body><section id=lazy></section>
        <script>
            var observer = new IntersectionObserver(function (entries) {
                if (entries[0].isIntersecting) {
                    document.getElementById('lazy').innerHTML = '<p>Lazy content revealed when the section scrolled into view.</p>';
                }
            });
            observer.observe(document.getElementById('lazy'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Lazy content revealed when the section scrolled into view"), result.html)
    }

    func testStyleDisplayNoneReflectsToAttribute() async throws {
        let html = """
        <html><body><div id=ad>advertisement</div>
        <script>document.getElementById('ad').style.display = 'none';</script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("display: none"), "expected reflected inline style:\n\(result.html)")
    }

    func testHiddenPropertyReflects() async throws {
        let html = """
        <html><body><div id=box>content</div>
        <script>document.getElementById('box').hidden = true;</script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("hidden"), result.html)
    }

    func testStopPropagationHaltsBubbling() async throws {
        let html = """
        <html><body><div id=outer><button id=btn>go</button></div>
        <script>
            var hits = 0;
            document.getElementById('outer').addEventListener('click', function () { hits++; });
            document.getElementById('btn').addEventListener('click', function (e) { e.stopPropagation(); });
            document.getElementById('btn').click();
            document.body.setAttribute('data-hits', String(hits));
        </script></body></html>
        """
        let result = await render(html)
        // The outer handler must not have run (bubbling stopped): hits stays 0.
        XCTAssertTrue(result.html.contains(#"data-hits="0""#), result.html)
    }
}

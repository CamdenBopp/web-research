// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Proxy` get/set traps — the primitive reactive frameworks (Vue 3, MobX, Valtio)
/// build on. A trap-driven store that re-renders on write is the canonical pattern.
final class JSProxyTests: XCTestCase {
    private func render(_ script: String, body: String = "") async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body>\(body)<script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testGetAndSetTraps() async throws {
        let result = await render("""
            const log = [];
            const p = new Proxy({ n: 1 }, {
                get(target, key) { log.push('get:' + key); return target[key]; },
                set(target, key, value) { log.push('set:' + key + '=' + value); target[key] = value; return true; }
            });
            p.n = 5;
            const read = p.n;
            document.body.setAttribute('data-read', String(read));
            document.body.setAttribute('data-log', log.join(','));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-read="5""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-log="set:n=5,get:n""#))
    }

    func testReactiveStoreReRenders() async throws {
        // A tiny reactive store: writes through a Proxy trigger a re-render, the
        // shape a lightweight framework uses to paint content.
        let result = await render("""
            const mount = document.getElementById('app');
            function render(state) {
                mount.innerHTML = '<article><h1>' + state.title + '</h1><p>Count is ' + state.count + ', a body long enough to read as content.</p></article>';
            }
            const state = new Proxy({ title: 'Reactive', count: 0 }, {
                set(target, key, value) { target[key] = value; render(target); return true; }
            });
            state.title = 'Reactive Render';
            state.count = 3;
        """, body: "<main id=app></main>")
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Reactive Render"), result.html)
        XCTAssertTrue(result.html.contains("Count is 3"))
    }

    func testProxyWithoutTrapsPassesThrough() async throws {
        let result = await render("""
            const p = new Proxy({ a: 10 }, {});
            p.b = 20;
            document.body.setAttribute('data-x', String(p.a + p.b));
        """)
        XCTAssertTrue(result.html.contains(#"data-x="30""#), result.html)
    }
}

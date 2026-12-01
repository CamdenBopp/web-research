// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Integration: the reactivity primitives (Proxy + Reflect + closures + effects)
/// compose into an actual Vue-3-core-style micro-framework that re-renders the DOM
/// when reactive state changes. If this works end-to-end, the reactive path holds.
final class JSReactiveFrameworkTests: XCTestCase {
    func testReactiveEffectsDriveRender() async throws {
        let html = """
        <html><body><main id="app"></main>
        <script>
            // A tiny reactivity core: reactive() tracks the running effect on read
            // and re-runs subscribers on write; effect() registers + runs.
            let activeEffect = null;
            const targetMap = new WeakMap();
            function track(target, key) {
                if (!activeEffect) return;
                let deps = targetMap.get(target);
                if (!deps) { deps = {}; targetMap.set(target, deps); }
                (deps[key] = deps[key] || []).push(activeEffect);
            }
            function trigger(target, key) {
                const deps = targetMap.get(target);
                if (deps && deps[key]) { for (const fn of deps[key]) fn(); }
            }
            function reactive(obj) {
                return new Proxy(obj, {
                    get(t, k, r) { track(t, k); return Reflect.get(t, k, r); },
                    set(t, k, v, r) { const ok = Reflect.set(t, k, v, r); trigger(t, k); return ok; }
                });
            }
            function effect(fn) { activeEffect = fn; fn(); activeEffect = null; }

            const state = reactive({ title: 'Reactive', count: 0 });
            const app = document.getElementById('app');
            effect(() => {
                app.innerHTML = '<article><h1>' + state.title + '</h1><p>The current count is ' +
                    state.count + ', in a paragraph long enough to read as real content.</p></article>';
            });

            state.count = 7;          // should re-run the render effect
            state.title = 'Reactive Complete';
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://example.com/")!,
                                             transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Reactive Complete"), result.html)   // last title write re-rendered
        XCTAssertTrue(result.html.contains("current count is 7"))               // count write re-rendered
        XCTAssertFalse(result.html.contains("current count is 0"))              // initial render replaced
    }
}

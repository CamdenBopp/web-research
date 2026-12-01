// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Reflect.*` — the API a Proxy handler forwards to. Vue 3-style reactivity uses
/// `Reflect.get`/`set` inside its traps.
final class JSReflectTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body><script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testReflectBasics() async throws {
        let result = await render("""
            const o = { a: 1 };
            Reflect.set(o, 'b', 2);
            document.body.setAttribute('data-get', String(Reflect.get(o, 'a') + Reflect.get(o, 'b')));
            document.body.setAttribute('data-has', String(Reflect.has(o, 'a')) + String(Reflect.has(o, 'z')));
            Reflect.deleteProperty(o, 'a');
            document.body.setAttribute('data-keys', Reflect.ownKeys(o).join(','));
            document.body.setAttribute('data-apply', String(Reflect.apply((x, y) => x + y, null, [3, 4])));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-get="3""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-has="truefalse""#))
        XCTAssertTrue(result.html.contains(#"data-keys="b""#))
        XCTAssertTrue(result.html.contains(#"data-apply="7""#))
    }

    func testProxyForwardingToReflect() async throws {
        // The canonical reactive pattern: trap tracks, then forwards to Reflect.
        let result = await render("""
            const reads = [];
            const p = new Proxy({ msg: 'hi' }, {
                get(t, k, r) { reads.push(k); return Reflect.get(t, k, r); },
                set(t, k, v, r) { return Reflect.set(t, k, v, r); }
            });
            p.msg = 'bye';
            const v = p.msg;
            document.body.setAttribute('data-v', v);
            document.body.setAttribute('data-reads', reads.join(','));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-v="bye""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-reads="msg""#))
    }
}

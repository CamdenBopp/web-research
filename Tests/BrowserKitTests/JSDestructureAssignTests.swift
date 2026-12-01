// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 6: destructuring *assignment* (not just binding) — `[a, b] = xs`,
/// `({ x, y } = obj)`, with rest and defaults — plus WeakMap/WeakSet.
final class JSDestructureAssignTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testArrayAssignmentSwapRestDefault() async throws {
        let html = """
        <html><body>
        <script>
            let a = 1;
            let b = 2;
            [a, b] = [b, a];                 // swap
            let head = 0;
            let tail = 0;
            [head, ...tail] = [10, 20, 30];  // rest
            let z = 0;
            [z = 99] = [];                   // default (piece is undefined)
            document.body.setAttribute('data-swap', a + ',' + b);
            document.body.setAttribute('data-rest', head + ':' + tail.join('-'));
            document.body.setAttribute('data-def', String(z));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-swap="2,1""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-rest="10:20-30""#))
        XCTAssertTrue(result.html.contains(#"data-def="99""#))
    }

    func testObjectAssignmentWithRenameRestDefault() async throws {
        let html = """
        <html><body>
        <script>
            let first = 0;
            let second = 0;
            let others = 0;
            ({ x: first, y: second, ...others } = { x: 'X', y: 'Y', z: 'Z', w: 'W' });
            let missing = 'kept';
            ({ nope: missing = 'fallback' } = {});
            document.body.setAttribute('data-obj', first + second + Object.keys(others).sort().join(''));
            document.body.setAttribute('data-missing', missing);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-obj="XYwz""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-missing="fallback""#))
    }

    func testAssignmentIntoMemberTargets() async throws {
        let html = """
        <html><body><div id=box></div>
        <script>
            const state = { title: '', count: 0 };
            [state.title, state.count] = ['Hello', 42];
            document.getElementById('box').textContent = state.title + ' ' + state.count;
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Hello 42"), "\(result.html)\n\(result.diagnostics)")
    }

    func testWeakMapAndWeakSet() async throws {
        let html = """
        <html><body>
        <script>
            const key = {};
            const wm = new WeakMap();
            wm.set(key, 'value');
            const ws = new WeakSet();
            ws.add(key);
            document.body.setAttribute('data-wm', wm.has(key) ? wm.get(key) : 'no');
            document.body.setAttribute('data-ws', String(ws.has(key)));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-wm="value""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-ws="true""#))
    }
}

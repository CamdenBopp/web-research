// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Circular and pathologically deep structures must fail loud, never overflow the
/// native stack. These would crash the test process if the guards regressed.
final class JSCycleSafetyTests: XCTestCase {
    private let url = URL(string: "https://example.com/")!
    private func render(_ script: String, body: String = "") async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body>\(body)<script>\(script)</script></body></html>",
                                url: url, transport: nil, limits: .default)
    }

    func testCircularJSONStringifyThrows() async throws {
        let result = await render("""
            const o = {}; o.self = o;
            try { JSON.stringify(o); document.body.setAttribute('data-r', 'no-throw'); }
            catch (e) { document.body.setAttribute('data-r', '' + e); }
        """)
        XCTAssertTrue(result.html.contains("Converting circular structure"), result.html)
    }

    func testDeeplyNestedJSONStringifyIsBounded() async throws {
        // 400 exceeds the stringify depth guard (so we test the bound) but is far
        // below the depth at which building/tearing down the chain itself is a risk.
        let result = await render("""
            let root = []; let cur = root;
            for (let i = 0; i < 400; i++) { const n = []; cur.push(n); cur = n; }
            try { JSON.stringify(root); document.body.setAttribute('data-r', 'ok'); }
            catch (e) { document.body.setAttribute('data-r', 'caught'); }
        """)
        XCTAssertTrue(result.html.contains(#"data-r="caught""#), "expected a bounded-depth throw: \(result.html)")
    }

    func testSelfAppendingNodeDoesNotCycle() async throws {
        let result = await render("""
            const box = document.getElementById('box');
            box.appendChild(box);            // must be refused, not cyclic
            box.appendChild(document.createElement('p')).textContent = 'child survived';
        """, body: "<div id='box'></div><article><p>Static article content that must survive the cyclic-append attempt on a sibling element.</p></article>")
        XCTAssertTrue(result.html.contains("Static article content"), result.html)
        XCTAssertTrue(result.html.contains("child survived"))
    }

    func testCyclicArrayToStringIsBounded() async throws {
        let result = await render("""
            const a = []; a.push(a); a.push('tail');
            const s = String(a);
            document.body.setAttribute('data-len', s.length < 5000 ? 'bounded' : 'huge');
        """)
        XCTAssertTrue(result.html.contains(#"data-len="bounded""#), result.html)
    }

    func testStructuredCloneOfCycleDoesNotCrash() async throws {
        let result = await render("""
            const o = { name: 'root' }; o.self = o;
            const copy = structuredClone(o);
            document.body.setAttribute('data-c', copy.name);
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-c="root""#), result.html)
    }
}

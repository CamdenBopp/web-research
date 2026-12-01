// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 9: Map/Set are iterable — `for (const [k, v] of map)`, `[...set]`,
/// `Array.from`, and destructuring — plus constructor initializers `new Map([...])`
/// / `new Set([...])`. Map/Set existed before but couldn't be iterated or seeded.
final class JSMapSetIterationTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testMapForOfWithEntryDestructuring() async throws {
        let html = """
        <html><body>
        <script>
            const m = new Map([['a', 1], ['b', 2]]);
            m.set('c', 3);
            const out = [];
            for (const [k, v] of m) { out.push(k + '=' + v); }
            document.body.setAttribute('data-map', out.join(','));
            document.body.setAttribute('data-size', String(m.size));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-map="a=1,b=2,c=3""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-size="3""#))
    }

    func testSetSpreadAndFrom() async throws {
        let html = """
        <html><body>
        <script>
            const s = new Set([1, 2, 2, 3, 3, 3]);
            const unique = [...s];
            const doubled = Array.from(s).map(n => n * 2);
            document.body.setAttribute('data-unique', unique.join(','));
            document.body.setAttribute('data-doubled', doubled.join(','));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-unique="1,2,3""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-doubled="2,4,6""#))
    }

    func testMapDrivenRender() async throws {
        // A realistic dedupe-and-render that leans on Map iteration.
        let html = """
        <html><body><ul id=list></ul>
        <script>
            const rows = [
                { id: 'p1', name: 'Alpha article about rendering' },
                { id: 'p1', name: 'Alpha article about rendering' },
                { id: 'p2', name: 'Beta article about extraction pipelines and how they behave' },
            ];
            const byId = new Map();
            for (const row of rows) { byId.set(row.id, row.name); }
            const list = document.getElementById('list');
            for (const [, name] of byId) {
                const li = document.createElement('li');
                li.textContent = name;
                list.appendChild(li);
            }
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Alpha article about rendering"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Beta article about extraction pipelines"))
    }
}

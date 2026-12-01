// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Two common idioms that were missing: spread in call arguments (f(...args),
/// el.append(...nodes), Math.max(...xs)) — the parser rejected the "..." in an
/// argument list even though it accepted it in an array literal — and
/// Array.prototype.flatMap. Both show up in ordinary first-party render code.
final class JSSpreadAndFlatMapTests: XCTestCase {
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
    }
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await render(html)
        return (r.html, r.diagnostics)
    }

    func testSpreadIntoFunctionCall() async throws {
        let r = await value("Math.max(...[3, 9, 4])")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"9\""), r.html)
    }

    func testSpreadMixedWithFixedArgs() async throws {
        // Fixed args before and after a spread must all land in order.
        let r = await value("[1].concat(...[[2, 3]], [4]).join('-')")
        XCTAssertTrue(r.html.contains("data-v=\"1-2-3-4\""), "\(r.html)\n\(r.diagnostics)")
    }

    func testSpreadNodesIntoAppend() async throws {
        let html = """
        <html><body><ul id="list"></ul>
        <script>
            const rows = ['a', 'b', 'c'].map(t => {
                const li = document.createElement('li');
                li.textContent = t;
                return li;
            });
            document.getElementById('list').append(...rows);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("<li>a</li><li>b</li><li>c</li>"), result.html)
    }

    func testFlatMap() async throws {
        let r = await value("[[1], [2, 3], [4]].flatMap(a => a).join(',')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"1,2,3,4\""), r.html)
    }

    func testFlatMapNonArrayResultsStayFlat() async throws {
        // A callback returning a scalar is not wrapped — flatMap flattens one level.
        let r = await value("[1, 2, 3].flatMap(x => x * 2).join(',')")
        XCTAssertTrue(r.html.contains("data-v=\"2,4,6\""), r.html)
    }

    func testFlatMapRealisticRender() async throws {
        let html = """
        <html><body><div id="tags"></div>
        <script>
            const posts = [{ tags: ['swift', 'ios'] }, { tags: ['web'] }];
            const all = posts.flatMap(p => p.tags);
            document.getElementById('tags').innerHTML = all.map(t => `<span>${t}</span>`).join('');
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("<span>swift</span>"), result.html)
        XCTAssertTrue(result.html.contains("<span>ios</span>"), result.html)
        XCTAssertTrue(result.html.contains("<span>web</span>"), result.html)
    }
}

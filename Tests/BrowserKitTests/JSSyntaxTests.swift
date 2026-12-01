// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 4: the modern-syntax parse-skips — async arrow/function expressions,
/// arrow parameter destructuring/defaults/rest, and computed object keys. Each
/// used to fail the whole script at parse time; now they run.
final class JSSyntaxTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String, transport: (any HTTPTransport)? = nil) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: transport, limits: .default)
    }

    func testArrowDestructuringParam() async throws {
        let html = """
        <html><body>
        <script>
            const items = [{ id: 1, name: 'alpha' }, { id: 2, name: 'beta' }];
            const names = items.map(({ name }) => name).join(',');
            document.body.setAttribute('data-n', names);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-n="alpha,beta""#), "\(result.html)\n\(result.diagnostics)")
    }

    func testArrowDefaultAndRestParams() async throws {
        let html = """
        <html><body>
        <script>
            const f = (a, b = 10, ...rest) => a + b + rest.length;
            document.body.setAttribute('data-a', String(f(1)));
            document.body.setAttribute('data-b', String(f(1, 2, 9, 9, 9)));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-a="11""#), result.html)  // 1 + 10 + 0
        XCTAssertTrue(result.html.contains(#"data-b="6""#))                 // 1 + 2 + 3
    }

    func testArrayDestructuringParamWithDefault() async throws {
        let html = """
        <html><body>
        <script>
            const first = ([head = 'none']) => head;
            document.body.setAttribute('data-p', first(['x']));
            document.body.setAttribute('data-q', first([]));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-p="x""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-q="none""#))
    }

    func testComputedObjectKeys() async throws {
        let html = """
        <html><body>
        <script>
            const key = 'dynamic';
            const obj = { [key]: 42, ['a' + 'b']: 7 };
            document.body.setAttribute('data-c', String(obj.dynamic + obj.ab));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-c="49""#), "\(result.html)\n\(result.diagnostics)")
    }

    func testAsyncFunctionExpression() async throws {
        let html = """
        <html><body>
        <script>
            const g = async function () { return await Promise.resolve(5) + 1; };
            g().then(v => document.body.setAttribute('data-x', String(v)));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-x="6""#), "\(result.html)\n\(result.diagnostics)")
    }

    func testAsyncArrowWithAwaitFetch() async throws {
        let transport = StubTransport(routes: ["/api/post": (200, #"{"title":"Async Title","body":"Body loaded by an async arrow that awaited a fetch and then rendered the result into the page, well past the substantial-content threshold."}"#)])
        let html = """
        <html><body><div id=app></div>
        <script>
            const load = async (url) => {
                const response = await fetch(url);
                const data = await response.json();
                document.title = data.title;
                document.getElementById('app').innerHTML = '<article><p>' + data.body + '</p></article>';
            };
            load('/api/post');
        </script></body></html>
        """
        let result = await render(html, transport: transport)
        XCTAssertTrue(result.html.contains("<title>Async Title</title>"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Body loaded by an async arrow"))
    }
}

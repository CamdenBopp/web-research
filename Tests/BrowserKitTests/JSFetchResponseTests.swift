// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The fetch Response surface used by first-party bootstrap code: response.ok /
/// .status guards, response.headers.get()/has() (case-insensitive), and the
/// modern `await fetch()` + `await response.json()` form (not just the .then
/// chain). headers.get used to be a stub returning null, so a content-type guard
/// threw.
final class JSFetchResponseTests: XCTestCase {
    func testHeadersGetIsCaseInsensitiveAndHasWorks() async throws {
        let html = """
        <html><body><div id="out"></div>
        <script>
            (async function () {
                const r = await fetch('/api');
                const out = document.getElementById('out');
                out.setAttribute('data-ct-lower', r.headers.get('content-type'));
                out.setAttribute('data-ct-mixed', r.headers.get('Content-Type'));
                out.setAttribute('data-has', String(r.headers.has('X-Total-Count')));
                out.setAttribute('data-missing', String(r.headers.get('x-nope')));
            })();
        </script></body></html>
        """
        let transport = HeaderTransport(status: 200,
                                        headers: ["Content-Type": "application/json; charset=utf-8", "X-Total-Count": "42"],
                                        body: "{}")
        let result = await JSRenderer.render(html: html, url: URL(string: "https://api.example/")!, transport: transport)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("data-ct-lower=\"application/json; charset=utf-8\""), result.html)
        XCTAssertTrue(result.html.contains("data-ct-mixed=\"application/json; charset=utf-8\""), result.html)
        XCTAssertTrue(result.html.contains("data-has=\"true\""), result.html)
        XCTAssertTrue(result.html.contains("data-missing=\"null\""), result.html)
    }

    func testAwaitFetchOkGuardThenJsonRenders() async throws {
        let html = """
        <html><body><main id="app"></main>
        <script>
            (async function () {
                const r = await fetch('/data');
                if (!r.ok) { return; }
                const data = await r.json();
                document.getElementById('app').innerHTML =
                    '<h1>' + data.heading + '</h1><p>' + data.body + '</p>';
            })();
        </script></body></html>
        """
        let transport = HeaderTransport(status: 200, headers: ["Content-Type": "application/json"],
                                        body: #"{"heading":"Fetched heading","body":"Body pulled over the network with await."}"#)
        let result = await JSRenderer.render(html: html, url: URL(string: "https://api.example/")!, transport: transport)
        XCTAssertTrue(result.html.contains("<h1>Fetched heading</h1>"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Body pulled over the network with await"), result.html)
    }

    /// A non-2xx response fails the r.ok guard, so nothing is rendered — and the
    /// tier doesn't crash on it.
    func testNotOkResponseRendersNothing() async throws {
        let html = """
        <html><body><main id="app">shell</main>
        <script>
            (async function () {
                const r = await fetch('/data');
                if (!r.ok) { document.getElementById('app').textContent = 'error ' + r.status; return; }
                document.getElementById('app').textContent = 'should not appear';
            })();
        </script></body></html>
        """
        let transport = HeaderTransport(status: 503, headers: [:], body: "unavailable")
        let result = await JSRenderer.render(html: html, url: URL(string: "https://api.example/")!, transport: transport)
        // Assert the exact rendered element: the success text also appears in the
        // inert <script> source, so a bare contains() would false-match there.
        XCTAssertTrue(result.html.contains("<main id=\"app\">error 503</main>"), result.html)
    }
}

/// A transport that returns one canned response carrying arbitrary headers.
private struct HeaderTransport: HTTPTransport {
    let status: Int
    let headers: [String: String]
    let body: String
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.com/")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (Data(body.utf8), response)
    }
}

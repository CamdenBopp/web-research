// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// XMLHttpRequest.getResponseHeader was a null stub, the same defect just fixed
/// for fetch. Legacy first-party code (and library fallbacks) still read a
/// response header to branch on content type or pagination. It's now wired to the
/// real response headers, case-insensitive, alongside getAllResponseHeaders.
final class JSXHRHeaderTests: XCTestCase {
    func testGetResponseHeaderIsCaseInsensitive() async throws {
        let html = """
        <html><body><div id="out"></div>
        <script>
            var xhr = new XMLHttpRequest();
            xhr.open('GET', '/api');
            xhr.onload = function () {
                var out = document.getElementById('out');
                out.setAttribute('data-ct', xhr.getResponseHeader('Content-Type'));
                out.setAttribute('data-total', xhr.getResponseHeader('x-total-count'));
                out.setAttribute('data-missing', String(xhr.getResponseHeader('x-nope')));
            };
            xhr.send();
        </script></body></html>
        """
        let transport = HeaderXHRTransport(status: 200,
                                           headers: ["Content-Type": "text/html; charset=utf-8", "X-Total-Count": "7"])
        let result = await JSRenderer.render(html: html, url: URL(string: "https://api.example/")!, transport: transport)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("data-ct=\"text/html; charset=utf-8\""), result.html)
        XCTAssertTrue(result.html.contains("data-total=\"7\""), result.html)
        XCTAssertTrue(result.html.contains("data-missing=\"null\""), result.html)
    }

    func testGetAllResponseHeadersListsThem() async throws {
        let html = """
        <html><body><div id="out"></div>
        <script>
            var xhr = new XMLHttpRequest();
            xhr.open('GET', '/api');
            xhr.onload = function () {
                document.getElementById('out').setAttribute('data-len', String(xhr.getAllResponseHeaders().length > 0));
                document.getElementById('out').textContent = xhr.getAllResponseHeaders();
            };
            xhr.send();
        </script></body></html>
        """
        let transport = HeaderXHRTransport(status: 200, headers: ["Content-Type": "application/json"])
        let result = await JSRenderer.render(html: html, url: URL(string: "https://api.example/")!, transport: transport)
        XCTAssertTrue(result.html.contains("data-len=\"true\""), result.html)
        XCTAssertTrue(result.html.contains("content-type: application/json"), result.html)
    }
}

private struct HeaderXHRTransport: HTTPTransport {
    let status: Int
    let headers: [String: String]
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.com/")!
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (Data("{}".utf8), response)
    }
}

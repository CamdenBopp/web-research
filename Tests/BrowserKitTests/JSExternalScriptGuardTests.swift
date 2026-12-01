// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A same-site `<script src>` that resolves to an HTML error page (a soft 404, or
/// a rewrite rule that serves the SPA shell for an unknown `.js` path) must not be
/// parsed as JavaScript. Doing so burns parse budget and files a misleading "could
/// not parse a script" diagnostic — exactly what happened live when a site's
/// jquery.min.js came back as a 207-byte HTML error page. The renderer should skip
/// it with an honest reason and keep running the page's real scripts.
final class JSExternalScriptGuardTests: XCTestCase {
    private let base = URL(string: "https://app.example/index.html")!

    /// Body sniff: transport reports 200 with no Content-Type (the common case), but
    /// the body is an HTML doctype. We must recognize it without trying to parse it.
    func testSoftFourOhFourHTMLBodyIsNotParsedAsScript() async throws {
        let html = """
        <html><body><div id="app"></div>
        <script src="/vendor/jquery.min.js"></script>
        <script>document.getElementById('app').textContent = 'inline script still ran';</script>
        </body></html>
        """
        let softError = "<!doctype html><html><head><title>404</title></head><body>Not found</body></html>"
        let transport = StubTransport(routes: ["/vendor/jquery.min.js": (200, softError)])

        let result = await JSRenderer.render(html: html, url: base, transport: transport)

        XCTAssertTrue(result.html.contains("inline script still ran"), result.html)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("not JavaScript") },
                      "expected an honest not-JavaScript diagnostic, got: \(result.diagnostics)")
        XCTAssertFalse(result.diagnostics.contains { $0.contains("could not parse a script") },
                       "HTML must never reach the JS parser: \(result.diagnostics)")
    }

    /// Content-Type sniff: a server that honestly labels the error page text/html is
    /// caught before the body is even examined.
    func testHTMLContentTypeIsRejected() async throws {
        let html = """
        <html><body><div id="app"></div>
        <script src="/bundle.js"></script>
        <script>document.getElementById('app').textContent = 'ok';</script>
        </body></html>
        """
        // A believable-looking JS body, but declared as text/html by the server.
        let body = "window.__data = { title: 'x' };"
        let transport = ContentTypeTransport(status: 200, contentType: "text/html; charset=utf-8", body: body)

        let result = await JSRenderer.render(html: html, url: base, transport: transport)

        XCTAssertTrue(result.html.contains(">ok<") || result.html.contains("ok</"), result.html)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("text/html") && $0.contains("not JavaScript") },
                      "expected the content-type reason, got: \(result.diagnostics)")
    }

    /// A genuine same-site script served with no headers still runs — the guard
    /// only rejects markup, never real JavaScript.
    func testGenuineScriptStillRuns() async throws {
        let html = """
        <html><body><div id="app"></div>
        <script src="/app.js"></script>
        </body></html>
        """
        let transport = StubTransport(routes: [
            "/app.js": (200, "document.getElementById('app').innerHTML = '<p>rendered by the fetched script</p>';")
        ])
        let result = await JSRenderer.render(html: html, url: base, transport: transport)
        XCTAssertTrue(result.html.contains("rendered by the fetched script"), result.html)
        XCTAssertFalse(result.diagnostics.contains { $0.contains("not JavaScript") }, "\(result.diagnostics)")
    }
}

/// A transport that returns one canned response carrying a Content-Type header,
/// so the header-based guard can be exercised (StubTransport sends no headers).
private struct ContentTypeTransport: HTTPTransport {
    let status: Int
    let contentType: String
    let body: String
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://example.com/")!
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": contentType])!
        return (Data(body.utf8), response)
    }
}

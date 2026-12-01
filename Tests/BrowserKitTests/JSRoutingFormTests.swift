// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// URLSearchParams strips a leading "?" (so `new URLSearchParams(location.search)`
/// — the standard SPA-routing read — works), and form.elements lists a form's
/// controls.
final class JSRoutingFormTests: XCTestCase {
    private func value(_ expr: String, url: String = "https://ex.com/app?page=2&sort=asc#s") async -> (html: String, diagnostics: [String]) {
        let html = """
        <html><body>
        <form id="f"><input name="q" value="hi"><select><option>a</option></select><button>go</button></form>
        <div id="o"></div>
        <script>var f=document.getElementById('f'); document.getElementById('o').setAttribute('data-v', String(\(expr)));</script>
        </body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: url)!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testURLSearchParamsStripsLeadingQuestionMark() async throws {
        let r = await value("new URLSearchParams(location.search).get('page')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"2\""), r.html)
    }

    func testURLSearchParamsMultipleParams() async throws {
        let r = await value("new URLSearchParams(location.search).get('sort')")
        XCTAssertTrue(r.html.contains("data-v=\"asc\""), r.html)
    }

    func testURLSearchParamsNoQuestionMarkStillWorks() async throws {
        let r = await value("new URLSearchParams('a=1&b=2').get('b')")
        XCTAssertTrue(r.html.contains("data-v=\"2\""), r.html)
    }

    func testFormElements() async throws {
        // input + select + button = 3 controls.
        let r = await value("f.elements.length")
        XCTAssertTrue(r.html.contains("data-v=\"3\""), r.html)
    }

    func testRoutingThenRender() async throws {
        // The common pattern: read a query param, render accordingly.
        let html = """
        <html><body><main id="view"></main>
        <script>
            var page = new URLSearchParams(location.search).get('page') || '1';
            document.getElementById('view').innerHTML = '<h1>Page ' + page + '</h1>';
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://ex.com/app?page=7")!, transport: nil)
        XCTAssertTrue(r.html.contains("<h1>Page 7</h1>"), r.html)
    }
}

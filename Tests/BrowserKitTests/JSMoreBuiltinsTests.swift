// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A batch of common built-ins a probe found missing: String.prototype.at,
/// Array.from over an array-like ({length: n}) with a map function, and
/// Promise.allSettled. Each shows up in ordinary first-party code.
final class JSMoreBuiltinsTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testStringAt() async throws {
        let last = await value("'hello'.at(-1)")
        XCTAssertTrue(last.diagnostics.isEmpty, "\(last.diagnostics)")
        XCTAssertTrue(last.html.contains("data-v=\"o\""), last.html)
        let first = await value("'hello'.at(0)")
        XCTAssertTrue(first.html.contains("data-v=\"h\""), first.html)
        let oob = await value("String('hi'.at(5))")
        XCTAssertTrue(oob.html.contains("data-v=\"undefined\""), oob.html)
    }

    func testArrayFromArrayLikeWithMapFn() async throws {
        let r = await value("Array.from({length: 4}, (_, i) => i * i).join(',')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"0,1,4,9\""), r.html)
    }

    func testPromiseAllSettled() async throws {
        // Assert inside the async function: the settled values are read after the
        // await, then written to the DOM (a bare String(asyncIIFE()) would just
        // stringify the still-pending promise).
        let html = """
        <html><body><div id="o"></div>
        <script>
            (async function () {
                const out = await Promise.allSettled([Promise.resolve(1), Promise.reject(new Error('nope'))]);
                document.getElementById('o').setAttribute('data-v',
                    out[0].status + ':' + out[0].value + '|' + out[1].status + ':' + out[1].reason.message);
            })();
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"fulfilled:1|rejected:nope\""), r.html)
    }

    func testAllSettledDrivesRender() async throws {
        let html = """
        <html><body><ul id="log"></ul>
        <script>
            (async function () {
                const results = await Promise.allSettled([Promise.resolve('ok-a'), Promise.reject(new Error('bad-b'))]);
                document.getElementById('log').innerHTML =
                    results.map(r => `<li>${r.status}</li>`).join('');
            })();
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(result.html.contains("<li>fulfilled</li>"), result.html)
        XCTAssertTrue(result.html.contains("<li>rejected</li>"), result.html)
    }
}

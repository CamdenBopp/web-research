// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// JSON.parse's second argument (the reviver) transforms each value bottom-up and
/// can drop keys by returning undefined. It was silently ignored.
final class JSONReviverTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testReviverTransformsNumbers() async throws {
        let r = await value("JSON.parse('{\"a\":1,\"b\":2}', function(k,v){ return typeof v === 'number' ? v * 10 : v; }).b")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"20\""), r.html)
    }

    func testReviverDropsKeyOnUndefined() async throws {
        let r = await value("""
            (function () {
                var o = JSON.parse('{"keep":1,"secret":2}', function(k,v){ return k === 'secret' ? undefined : v; });
                return Object.keys(o).join(',');
            })()
        """)
        XCTAssertTrue(r.html.contains("data-v=\"keep\""), r.html)
    }

    func testReviverWalksNested() async throws {
        let r = await value("""
            (function () {
                var o = JSON.parse('{"list":[1,2,3]}', function(k,v){ return typeof v === 'number' ? v + 1 : v; });
                return o.list.join('-');
            })()
        """)
        XCTAssertTrue(r.html.contains("data-v=\"2-3-4\""), r.html)
    }

    func testNoReviverStillWorks() async throws {
        let r = await value("JSON.parse('{\"a\":5}').a")
        XCTAssertTrue(r.html.contains("data-v=\"5\""), r.html)
    }
}

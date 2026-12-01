// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Object literals with numeric keys ({0: 'a', 404: 'Not Found'}) used to fail to
/// parse ("expected property name"). They now parse to string keys in canonical
/// form, matching JS, so status-code and index lookup maps work.
final class JSNumericKeyTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testNumericKeyLookupByIndex() async throws {
        let r = await value("({0: 'zero', 1: 'one'})[1]")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"one\""), r.html)
    }

    func testStatusCodeMap() async throws {
        let r = await value("""
            (function () {
                const messages = { 200: 'OK', 404: 'Not Found', 500: 'Server Error' };
                return messages[404];
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"Not Found\""), r.html)
    }

    func testNumericKeyIsStringKey() async throws {
        // The key is the canonical string "42", reachable via a string subscript too.
        let r = await value("({42: 'answer'})['42']")
        XCTAssertTrue(r.html.contains("data-v=\"answer\""), r.html)
    }

    func testMixedNumericAndNamedKeys() async throws {
        let r = await value("""
            (function () {
                const o = { 0: 'a', name: 'b', 2: 'c' };
                return Object.keys(o).sort().join(',');
            })()
        """)
        XCTAssertTrue(r.html.contains("data-v=\"0,2,name\""), r.html)
    }
}

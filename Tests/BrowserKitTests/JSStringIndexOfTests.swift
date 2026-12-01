// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// String indexOf honors its fromIndex argument and lastIndexOf exists — common
/// string-search operations a probe found missing/wrong.
final class JSStringIndexOfTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testIndexOfFromIndex() async throws {
        let r = await value("'abcabc'.indexOf('c', 3) + ',' + 'abcabc'.indexOf('a', 1) + ',' + 'abcabc'.indexOf('a')")
        XCTAssertEqual(v(r.html), "5,3,0", r.html)
    }

    func testIndexOfNotFoundFromIndex() async throws {
        let r = await value("'hello'.indexOf('h', 1)")
        XCTAssertEqual(v(r.html), "-1", r.html)
    }

    func testLastIndexOf() async throws {
        let r = await value("'abcabc'.lastIndexOf('a') + ',' + 'abcabc'.lastIndexOf('bc') + ',' + 'abc'.lastIndexOf('z')")
        XCTAssertEqual(v(r.html), "3,4,-1", r.html)
    }

    func testIndexOfNoFromIndexStillWorks() async throws {
        let r = await value("'hello world'.indexOf('world')")
        XCTAssertEqual(v(r.html), "6", r.html)
    }
}

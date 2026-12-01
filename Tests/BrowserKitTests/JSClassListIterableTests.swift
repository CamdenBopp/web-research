// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// classList (a DOMTokenList) is now iterable — spread, for-of, forEach, and item()
/// — and hasChildNodes() exists. Both are common in DOM-walking render code.
final class JSClassListIterableTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><div id=\"t\" class=\"card wide active\"></div><script>var t=document.getElementById('t'); document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testSpreadClassList() async throws {
        let r = await value("[...t.classList].join('-')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"card-wide-active\""), r.html)
    }

    func testForOfClassList() async throws {
        let r = await value("(function(){var out=''; for (var c of t.classList) { out += c[0]; } return out;})()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"cwa\""), r.html) // first letters
    }

    func testClassListForEachAndItem() async throws {
        let r = await value("(function(){var n=0; t.classList.forEach(function(){n++;}); return n + ':' + t.classList.item(1);})()")
        XCTAssertTrue(r.html.contains("data-v=\"3:wide\""), r.html)
    }

    func testHasChildNodes() async throws {
        let r = await value("(function(){var empty=document.createElement('div'); t.innerHTML='<i>x</i>'; return t.hasChildNodes() + ',' + empty.hasChildNodes();})()")
        XCTAssertTrue(r.html.contains("data-v=\"true,false\""), r.html)
    }

    func testArrayFromClassList() async throws {
        let r = await value("Array.from(t.classList).length")
        XCTAssertTrue(r.html.contains("data-v=\"3\""), r.html)
    }
}

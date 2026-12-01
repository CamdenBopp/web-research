// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round-10 fixes: full CSS style manipulation (any property via camelCase/kebab,
/// cssText, setProperty/getPropertyValue backed by the persistent style attribute),
/// the addEventListener { once } option, and startsWith/endsWith honoring position.
final class JSStyleEventStringTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"t\"></div><div id=\"o\"></div><script>var t=document.getElementById('t'); document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testStyleSetPropertyPersists() async throws {
        // A fresh style object is made per .style access; setProperty must persist.
        let r = await value("(function(){ t.style.setProperty('color','red'); return t.style.getPropertyValue('color'); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"red\""), r.html)
    }

    func testStyleCamelCaseProperty() async throws {
        let r = await value("(function(){ t.style.fontSize = '14px'; return t.getAttribute('style'); })()")
        XCTAssertTrue(r.html.contains("font-size: 14px"), r.html)
    }

    func testStyleCssText() async throws {
        let r = await value("(function(){ t.style.cssText = 'color: blue; font-size: 12px'; return t.style.color + '/' + t.style.fontSize; })()")
        XCTAssertTrue(r.html.contains("data-v=\"blue/12px\""), r.html)
    }

    func testStyleDisplayStillWorks() async throws {
        let r = await value("(function(){ t.style.display = 'none'; return t.getAttribute('style'); })()")
        XCTAssertTrue(r.html.contains("display: none"), r.html)
    }

    func testListenerOnce() async throws {
        let r = await value("(function(){ var n=0; t.addEventListener('click', function(){n++;}, {once:true}); t.click(); t.click(); t.click(); return n; })()")
        XCTAssertTrue(r.html.contains("data-v=\"1\""), r.html)
    }

    func testStartsWithPosition() async throws {
        let r = await value("'hello'.startsWith('llo', 2)")
        XCTAssertTrue(r.html.contains("data-v=\"true\""), r.html)
    }

    func testEndsWithPosition() async throws {
        let r = await value("'hello'.endsWith('ell', 4)")
        XCTAssertTrue(r.html.contains("data-v=\"true\""), r.html)
    }

    func testStartsWithNoPositionStillWorks() async throws {
        let r = await value("'hello'.startsWith('he') + ',' + 'hello'.startsWith('llo')")
        XCTAssertTrue(r.html.contains("data-v=\"true,false\""), r.html)
    }
}

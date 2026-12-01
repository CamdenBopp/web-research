// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A property defined with `Object.defineProperty` is non-enumerable unless the
/// descriptor sets `enumerable: true` (the JS default). Non-enumerable keys are
/// hidden from `Object.keys`/`for-in`/spread/`JSON.stringify` but remain readable
/// and appear in `getOwnPropertyNames` — the pattern libraries use to hide state.
final class JSNonEnumerableTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testDefinePropertyIsNonEnumerableByDefault() async throws {
        let r = await value("(function(){ var o = { a: 1 }; Object.defineProperty(o, 'hidden', { value: 2 }); return Object.keys(o).join(','); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "a", r.html)
    }

    func testGetOwnPropertyNamesIncludesNonEnumerable() async throws {
        let r = await value("(function(){ var o = { a: 1 }; Object.defineProperty(o, 'hidden', { value: 2 }); return Object.getOwnPropertyNames(o).join(','); })()")
        XCTAssertEqual(v(r.html), "a,hidden", r.html)
    }

    func testExplicitEnumerableTrueShows() async throws {
        let r = await value("(function(){ var o = { a: 1 }; Object.defineProperty(o, 'vis', { value: 2, enumerable: true }); return Object.keys(o).join(','); })()")
        XCTAssertEqual(v(r.html), "a,vis", r.html)
    }

    func testNonEnumerableStillReadableAndSkippedByJSON() async throws {
        let r = await value("(function(){ var o = { a: 1 }; Object.defineProperty(o, 'h', { value: 9 }); return o.h + '|' + o.hasOwnProperty('h') + '|' + JSON.stringify(o); })()")
        // The `"` in the JSON are HTML-escaped inside the attribute value.
        XCTAssertEqual(v(r.html), "9|true|{&quot;a&quot;:1}", r.html)
    }
}

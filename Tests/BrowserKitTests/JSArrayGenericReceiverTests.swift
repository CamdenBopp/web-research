// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Array.prototype.slice.call(x, …)` — the idiom that turns `arguments` (and other
/// array-likes) into a real array. It is everywhere in generic code; preact's
/// `createElement` uses `[].slice.call(arguments, 2)` to collect a component's
/// children, so getting it wrong left multi-child components empty. `slice` must
/// operate on the receiver passed by `.call`, not the array it was read from.
final class JSArrayGenericReceiverTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testSliceCallOnArgumentsWithStart() async throws {
        let r = await value("(function(){ return [].slice.call(arguments, 2).join(','); })(10,20,30,40,50)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "30,40,50", r.html) // sliced from index 2 of arguments, not of []
    }

    func testSliceCallOnArgumentsWholeList() async throws {
        let r = await value("(function(){ return [].slice.call(arguments).length; })('a','b','c','d')")
        XCTAssertEqual(v(r.html), "4", r.html)
    }

    func testNormalSliceStillUsesItsOwnArray() async throws {
        // The fix must not regress a plain method call, where this === the array.
        let r = await value("[1,2,3,4,5].slice(1, 3).join(',')")
        XCTAssertEqual(v(r.html), "2,3", r.html)
    }
}

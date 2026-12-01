// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A NaN/Infinity index must not trap `Int(Double)` — real minified code (eta hit
/// this) passes non-finite values into slice/charAt/splice/index. `toInt` clamps
/// instead of crashing, so these evaluate to a value rather than aborting the render.
/// The test completing at all proves no trap occurred.
final class JSNonFiniteIndexCrashTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testSliceWithNaN() async throws {
        let r = await value("'hello'.slice(NaN)") // NaN → 0
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "hello", r.html)
    }

    func testSpliceWithNaN() async throws {
        let r = await value("(function(){ var a = [1, 2, 3]; a.splice(NaN, NaN); return a.length; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "3", r.html)
    }

    func testIndexWithInfinityIsUndefinedNotCrash() async throws {
        let r = await value("String([1, 2, 3][Infinity])")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "undefined", r.html)
    }

    func testParseIntNaNRadix() async throws {
        let r = await value("parseInt('10', NaN)") // NaN radix → base 10
        XCTAssertEqual(v(r.html), "10", r.html)
    }
}

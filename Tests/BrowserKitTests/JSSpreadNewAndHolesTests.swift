// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Two array-shaped forms minified/transpiled bundles emit: spread arguments in a
/// `new` expression (`new F(...args)`) and array-literal elisions (`[1, , 3]`).
final class JSSpreadNewAndHolesTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testSpreadArgumentsInNew() async throws {
        let r = await value("(function(){ function Point(x, y){ this.sum = x + y; } var args = [3, 4]; return new Point(...args).sum; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "7", r.html)
    }

    func testSpreadMixedWithFixedArgsInNew() async throws {
        let r = await value("(function(){ function J(a, b, c){ this.s = a + '-' + b + '-' + c; } var rest = [2, 3]; return new J(1, ...rest).s; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1-2-3", r.html)
    }

    func testArrayElisionIsUndefined() async throws {
        let r = await value("(function(){ var a = [1, , 3]; return a.length + ':' + (a[1] === undefined) + ':' + a[2]; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "3:true:3", r.html)
    }

    func testArraySpreadStillWorksAlongsideHoleHandling() async throws {
        let r = await value("(function(){ var mid = [1, 2]; return [0, ...mid, 3].join(','); })()")
        XCTAssertEqual(v(r.html), "0,1,2,3", r.html)
    }
}

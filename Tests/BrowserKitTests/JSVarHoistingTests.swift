// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `var` hoists to the enclosing function (or global) scope, unlike `let`/`const`,
/// which stay block-scoped. Minified bundles rely on this constantly — declaring a
/// `var` inside an `if`/loop/block and using it afterwards. Getting it wrong left
/// those bindings `undefined` after the block, which threw on the next property read.
final class JSVarHoistingTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testVarInBlockVisibleAfter() async throws {
        let r = await value("(function(){ { var s = 5; } return s; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "5", r.html)
    }

    func testVarInTakenIfVisibleAfter() async throws {
        // The exact shape that blocked mithril: `if (…) { var m = {…}; }` then `m.x`.
        let r = await value("(function(){ if (true) { var m = { mount: 1 }; } return m.mount; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1", r.html)
    }

    func testVarHoistedUndefinedBeforeDeclaration() async throws {
        // Used before its declaration: hoisted binding exists as undefined, no error.
        let r = await value("(function(){ var before = typeof s; var s = 9; return before + ':' + s; })()")
        XCTAssertEqual(v(r.html), "undefined:9", r.html)
    }

    func testVarInUntakenBranchIsHoisted() async throws {
        // The branch never runs, but the `var` is still hoisted (declared), so reading
        // it is `undefined`, not a ReferenceError.
        let r = await value("(function(){ if (false) { var gone = 1; } return typeof gone; })()")
        XCTAssertEqual(v(r.html), "undefined", r.html)
    }

    func testBareVarDoesNotClobberEarlierValue() async throws {
        // `var x;` with no initializer must not reset a value x already holds.
        let r = await value("(function(){ var x = 3; var x; return String(x); })()")
        XCTAssertEqual(v(r.html), "3", r.html)
    }

    func testLetStaysBlockScoped() async throws {
        // The counterpart: `let` must NOT leak out of its block.
        let r = await value("(function(){ var out = 'x'; { let s = 5; out = String(s); } return out + ':' + (typeof s); })()")
        XCTAssertEqual(v(r.html), "5:undefined", r.html)
    }

    func testVarForLoopCounterSurvivesLoop() async throws {
        let r = await value("(function(){ for (var i = 0; i < 3; i++) {} return i; })()")
        XCTAssertEqual(v(r.html), "3", r.html)
    }
}

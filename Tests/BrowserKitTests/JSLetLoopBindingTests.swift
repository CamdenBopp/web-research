// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A `let`/`const` loop variable in a C-style `for` gets a fresh binding each
/// iteration, so a closure created in the body captures that iteration's value —
/// the semantic behind the classic "closures in a loop" fix. `var` keeps one
/// shared, function-scoped binding.
final class JSLetLoopBindingTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testLetLoopClosuresCapturePerIteration() async throws {
        let r = await value("(function(){ var fns = []; for (let i = 0; i < 3; i++) { fns.push(function(){ return i; }); } return fns[0]() + '' + fns[1]() + fns[2](); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "012", r.html)
    }

    func testVarLoopClosuresShareOneBinding() async throws {
        let r = await value("(function(){ var fns = []; for (var i = 0; i < 3; i++) { fns.push(function(){ return i; }); } return fns.map(function(f){ return f(); }).join(''); })()")
        XCTAssertEqual(v(r.html), "333", r.html) // var is function-scoped: all see the final 3
    }

    func testLetLoopArithmeticUnaffected() async throws {
        let r = await value("(function(){ var s = 0; for (let i = 0; i < 5; i++) { s += i; } return s; })()")
        XCTAssertEqual(v(r.html), "10", r.html)
    }
}

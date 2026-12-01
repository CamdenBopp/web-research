// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The comma/sequence operator, empty statements, return-with-sequence, and
/// assignment in ternary branches — all pervasive in minified framework bundles
/// (they unblocked hyperapp and mithril from parsing).
final class JSSequenceEmptyStmtTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testSequenceInParens() async throws {
        let r = await value("(1, 2, 3)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "3", r.html) // comma operator yields the last value
    }

    func testSequenceWithSideEffects() async throws {
        let r = await value("(function(){ var a; var b = (a = 1, a + 10); return a + ':' + b; })()")
        XCTAssertEqual(v(r.html), "1:11", r.html)
    }

    func testEmptyStatementInIfElse() async throws {
        let r = await value("(function(){ var out = 'x'; if (false) ; else { out = 'else-ran'; } return out; })()")
        XCTAssertEqual(v(r.html), "else-ran", r.html)
    }

    func testReturnSequence() async throws {
        let r = await value("(function(){ return 1, 2, 3; })()")
        XCTAssertEqual(v(r.html), "3", r.html)
    }

    func testAssignmentInTernaryBranch() async throws {
        let r = await value("(function(){ var a, b; var c = true ? a = 5 : b = 6; return a + ':' + c; })()")
        XCTAssertEqual(v(r.html), "5:5", r.html)
    }

    func testForHeadSequences() async throws {
        // Comma in for-init and for-update (minified-loop idiom).
        let r = await value("(function(){ var s = ''; for (var i = 0, j = 3; i < 3; i++, j--) { s += i + '' + j + ' '; } return s.trim(); })()")
        XCTAssertEqual(v(r.html), "03 12 21", r.html)
    }

    func testSwitchSequenceSubjectEvaluatesLastValue() async throws {
        // `switch (a = 5, a + 1)` runs the side effect then switches on the last
        // value — mithril folds work into the switch head exactly this way.
        let r = await value("(function(){ var out = '', a; switch (a = 5, a + 1) { case 6: out = 'six'; break; default: out = 'no'; } return out + ':' + a; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "six:5", r.html)
    }
}

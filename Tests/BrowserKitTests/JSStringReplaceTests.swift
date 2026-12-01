// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `String.prototype.replace` uses JS replacement-pattern semantics ($&, $$, $`,
/// $', $n), which differ from the underlying NSRegularExpression template syntax —
/// getting them wrong broke `escapeRegExp` (`.replace(/…/g, "\\$&")`), which every
/// template library builds its tag regex with. And a match result carries `.index`.
final class JSStringReplaceTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testDollarAmpWholeMatch() async throws {
        // escapeRegExp's exact shape: each special char → backslash + itself.
        let r = await value(#"'{}'.replace(/[{}]/g, '\\$&')"#)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), #"\{\}"#, r.html)
    }

    func testDollarDollarIsLiteralDollar() async throws {
        let r = await value("'price'.replace(/i/, '$$')")
        XCTAssertEqual(v(r.html), "pr$ce", r.html)
    }

    func testPrefixAndSuffixPatterns() async throws {
        let r = await value("'a-b'.replace(/-/, '$`+$\\'')") // $` = "a", $' = "b" → "a+b" replaces "-"
        XCTAssertEqual(v(r.html), "aa+bb", r.html)
    }

    func testNumberedGroups() async throws {
        let r = await value("'2024-01'.replace(/(\\d+)-(\\d+)/, '$2/$1')")
        XCTAssertEqual(v(r.html), "01/2024", r.html)
    }

    func testGlobalReplaceKeepsPatternPerMatch() async throws {
        let r = await value("'a1b2'.replace(/(\\d)/g, '[$1]')")
        XCTAssertEqual(v(r.html), "a[1]b[2]", r.html)
    }

    func testMatchResultHasIndex() async throws {
        let r = await value("(function(){ var m = 'abcXYZ'.match(/XYZ/); return m.index + ':' + m[0] + ':' + m.input; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "3:XYZ:abcXYZ", r.html)
    }
}

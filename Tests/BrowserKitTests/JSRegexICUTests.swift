// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// JS and ICU (NSRegularExpression) regex mostly agree, but inside a character
/// class JS treats `[` and `&` as literal while ICU reads `[` as a nested class
/// and `&&` as set intersection. The translator escapes those so a JS class means
/// the same to ICU — regex-heavy libraries (lodash's path/tag regexes) need it.
final class JSRegexICUTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testBracketInsideClassIsLiteral() async throws {
        // `[^[\]]` — "not [ or ]". ICU would misread the inner `[` without translation.
        let r = await value("(function(){ var re = /[^[\\]]+/; return re.test('abc') + ':' + re.test('['); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true:false", r.html)
    }

    func testBracketClassReplace() async throws {
        let r = await value("'a[b]c'.replace(/[^[\\]]/g, '_')")
        XCTAssertEqual(v(r.html), "_[_]_", r.html) // only non-bracket chars replaced
    }

    func testAmpersandInClassIsLiteral() async throws {
        let r = await value("(function(){ return /[a&b]/.test('&'); })()")
        XCTAssertEqual(v(r.html), "true", r.html)
    }

    func testTranslatorLeavesNormalRegexUnchanged() async throws {
        let r = await value("'2020-05-15'.replace(/(\\d+)-(\\d+)-(\\d+)/, '$3/$2/$1')")
        XCTAssertEqual(v(r.html), "15/05/2020", r.html)
    }

    func testLiteralBracesCompile() async throws {
        // `{` / `}` that aren't a valid quantifier are literal in JS but a syntax
        // error in ICU — the translator escapes them.
        let r = await value("(function(){ return /a{b/.test('a{b') + ':' + /a}b/.test('a}b'); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true:true", r.html)
    }

    func testQuantifierBracesPreserved() async throws {
        let r = await value("/\\d{2,4}/.exec('12345')[0] + ':' + /x{3}/.test('xxx')")
        XCTAssertEqual(v(r.html), "1234:true", r.html)
    }
}

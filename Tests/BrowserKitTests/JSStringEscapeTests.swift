// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// String and template literals must decode the full JS escape set, not just
/// `\n`/`\t`. Before this, `\uXXXX`, `\u{…}`, `\xHH`, and `\b`/`\f`/`\v` had their
/// backslash stripped and the rest kept verbatim, so `'́'.length` was 6 (the
/// literal characters `u0301`) instead of 1. Minified bundles and inline JSON-ish
/// scripts lean on `\u` escapes constantly, so this silently mangled their text.
final class JSStringEscapeTests: XCTestCase {
    private func value(_ expr: String) async -> String {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        return r.html.range(of: "data-v=\"").map { String(r.html[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?"
    }

    func testUnicodeEscapeFourDigit() async throws {
        let a = await value("'\\u00e9'"); XCTAssertEqual(a, "é")
        let b = await value("'\\u0041\\u0042'"); XCTAssertEqual(b, "AB")
    }

    func testCombiningMarkKeepsBothUnits() async throws {
        // e + combining acute: two UTF-16 units, not the six literal chars of `u0301`.
        let a = await value("'e\\u0301'.length"); XCTAssertEqual(a, "2")
    }

    func testUnicodeCodePointBrace() async throws {
        let a = await value("'\\u{1F600}'.codePointAt(0)"); XCTAssertEqual(a, "128512")
        let b = await value("'\\u{1F600}'.length"); XCTAssertEqual(b, "2") // one astral scalar = 2 UTF-16 units
    }

    func testSurrogatePairCombines() async throws {
        let a = await value("'\\uD83D\\uDE00'.codePointAt(0)"); XCTAssertEqual(a, "128512")
        let b = await value("'\\uD83D\\uDE00'.length"); XCTAssertEqual(b, "2")
    }

    func testHexEscape() async throws {
        let a = await value("'\\x41\\x42'"); XCTAssertEqual(a, "AB")
    }

    func testControlEscapes() async throws {
        let a = await value("'\\b'.charCodeAt(0)+','+'\\f'.charCodeAt(0)+','+'\\v'.charCodeAt(0)")
        XCTAssertEqual(a, "8,12,11")
    }

    func testTemplateLiteralDecodesEscapes() async throws {
        let a = await value("`\\u00e9-\\x41`"); XCTAssertEqual(a, "é-A")
        let b = await value("`a\\${b}c`"); XCTAssertEqual(b, "a${b}c") // `\$` stays a literal dollar in templates
    }

    func testMalformedEscapeDegradesToLiteral() async throws {
        let a = await value("'\\u12'"); XCTAssertEqual(a, "u12")
        let b = await value("'\\xZ'"); XCTAssertEqual(b, "xZ")
    }

    func testEscapeInComputedKey() async throws {
        let a = await value("(function(){var o={};o['a\\u0062c']=1;return Object.keys(o)[0]})()")
        XCTAssertEqual(a, "abc")
    }
}

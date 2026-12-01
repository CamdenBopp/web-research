// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import SwiftSoup
@testable import BrowserKit

/// `ScriptElements` replaces `script[type=…]` and `script#…` selectors, so it
/// must pick the same elements, in the same order, as SwiftSoup's own matching.
final class ScriptElementsTests: XCTestCase {
    private let html = """
    <html><head>
    <script type="application/ld+json">{"a":1}</script>
    <script type="Application/LD+JSON">{"b":2}</script>
    <script type="  application/ld+json\r\n">{"c":3}</script>
    <script type="application/ld+json; charset=utf-8">{"d":4}</script>
    <script type="">{}</script>
    <script>{}</script>
    <link type="application/ld+json" href="/x">
    </head><body>
    <script type="application/json" id="__NEXT_DATA__">{"n":1}</script>
    <script type="application/json" id="__next_data__">{"n":2}</script>
    <input type="application/json">
    <div><script type="APPLICATION/JSON">{"e":5}</script></div>
    <script type="application/\u{212A}json">{"kelvin":1}</script>
    </body></html>
    """

    private func assertSame(_ lhs: [Element], _ rhs: [Element], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(lhs.map(ObjectIdentifier.init), rhs.map(ObjectIdentifier.init), file: file, line: line)
    }

    func testWithTypeMatchesAttributeSelector() throws {
        let document = try SwiftSoup.parse(html)
        for type in ["application/ld+json", "application/json"] {
            let selected = try document.select("script[type=\(type)]").array()
            XCTAssertFalse(selected.isEmpty, type)
            assertSame(ScriptElements.withType(type, in: document), selected)
        }
        XCTAssertEqual(ScriptElements.withType("application/ld+json", in: document).count, 3)
    }

    func testWithIDMatchesIDSelector() throws {
        let document = try SwiftSoup.parse(html)
        let selected = try XCTUnwrap(document.select("script#__NEXT_DATA__").first())
        XCTAssertTrue(ScriptElements.withID("__NEXT_DATA__", in: document) === selected)
        XCTAssertNil(ScriptElements.withID("missing", in: document))
    }
}

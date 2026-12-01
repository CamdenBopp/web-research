// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import HTMLDOM

final class HTMLDOMTests: XCTestCase {
    func testParseAndXPath() {
        let doc = HTMLDocument.parse(html: "<html><body><div id='main'><p class='x'>Hello <b>world</b></p></div></body></html>")
        let xpath = XPath(document: doc)
        let bolds = xpath.query("//div[@id='main']//b")
        XCTAssertEqual(bolds.count, 1)
        XCTAssertEqual(bolds.first?.textContent, "world")
        let p = doc.getElementsByTagName("p").first
        XCTAssertEqual(p?.getAttribute("class"), "x")
        XCTAssertEqual(p?.textContent, "Hello world")
    }

    func testMutation() {
        let doc = HTMLDocument.parse(html: "<html><body><div><p>one</p><p>two</p></div></body></html>")
        let div = doc.getElementsByTagName("div").first!
        let ps = div.getElementsByTagName("p")
        XCTAssertEqual(ps.count, 2)
        ps[0].remove()
        XCTAssertEqual(div.getElementsByTagName("p").count, 1)
        let strong = doc.createElement("strong", "hi")
        div.appendChild(strong)
        XCTAssertTrue(div.innerHTML.contains("<strong>hi</strong>"))
        div.innerHTML = "<em>replaced</em>"
        XCTAssertEqual(div.getElementsByTagName("em").count, 1)
        XCTAssertEqual(div.textContent, "replaced")
    }

    func testEntitiesAndPreg() {
        XCTAssertEqual("Fish &amp; Chips &#8212; &eacute;".decodingHTMLEntities(), "Fish & Chips — é")
        XCTAssertEqual(Preg.replace("\\s+", " ", "a   b\n c"), "a b c")
        XCTAssertTrue(Preg.match("(?i)hello", "say HELLO"))
    }
}

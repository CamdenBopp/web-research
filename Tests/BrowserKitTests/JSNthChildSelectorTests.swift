// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Structural pseudo-class selectors — `:nth-child(n|odd|even)`, `:first-child`,
/// `:last-child`, `:only-child` — pick elements by sibling position. They were
/// parsed but ignored (so `li:nth-child(2)` matched any `li`); now they filter.
/// Unknown pseudos (`:hover`) are still ignored, so they don't drop matches.
final class JSNthChildSelectorTests: XCTestCase {
    private let list = "<ul><li>1</li><li>2</li><li>3</li><li>4</li></ul>"
    private func run(_ setup: String, _ query: String) async -> (String, [String]) {
        let html = "<html><body><div id=\"app\">\(setup)</div><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(query)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html.range(of: "data-v=\"").map { String(r.html[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?", r.diagnostics)
    }

    func testNthChildLiteral() async throws {
        let (v, d) = await run(list, "document.querySelector('li:nth-child(2)').textContent")
        XCTAssertTrue(d.isEmpty, "\(d)")
        XCTAssertEqual(v, "2")
    }

    func testFirstAndLastChild() async throws {
        let (a, _) = await run(list, "document.querySelector('li:first-child').textContent")
        let (b, _) = await run(list, "document.querySelector('li:last-child').textContent")
        XCTAssertEqual(a, "1"); XCTAssertEqual(b, "4")
    }

    func testNthChildOddEven() async throws {
        let (odd, _) = await run(list, "document.querySelectorAll('li:nth-child(odd)').length")
        let (even, _) = await run(list, "Array.prototype.map.call(document.querySelectorAll('li:nth-child(even)'), function(x){return x.textContent;}).join('')")
        XCTAssertEqual(odd, "2"); XCTAssertEqual(even, "24")
    }

    func testUnknownPseudoIgnored() async throws {
        let (v, _) = await run(list, "document.querySelectorAll('li:hover').length")
        XCTAssertEqual(v, "4") // :hover unknown → ignored, all match
    }
}

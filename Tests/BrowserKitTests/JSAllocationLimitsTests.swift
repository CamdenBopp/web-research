// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Allocation-DoS hardening: a hostile page must not crash or hang the reader with
/// a giant/`Infinity` allocation. These would previously OOM or trap `Int(_:)`.
final class JSAllocationLimitsTests: XCTestCase {
    private let url = URL(string: "https://example.com/")!
    private let article = "<article><p>" + String(repeating: "Real article body that must survive a sibling script's abusive allocation attempt. ", count: 4) + "</p></article>"

    private func render(_ script: String) async -> JSRenderResult {
        let html = "<html><body>\(article)<script>\(script)</script></body></html>"
        return await JSRenderer.render(html: html, url: url, transport: nil, limits: .default)
    }

    func testHugeStringRepeatFailsLoud() async throws {
        let result = await render("document.body.setAttribute('data-x', 'x'.repeat(1000000000000));")
        XCTAssertTrue(result.diagnostics.contains { $0.contains("RangeError") || $0.contains("uncaught") }, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Real article body"), "content must survive")
    }

    func testInfiniteRepeatDoesNotTrap() async throws {
        // Int(Double.infinity) traps — this must be a clean diagnostic, not a crash.
        let result = await render("'x'.repeat(Infinity);")
        XCTAssertTrue(result.html.contains("Real article body"))
    }

    func testHugeArrayLengthFailsLoud() async throws {
        let result = await render("const a = new Array(1e20); document.body.setAttribute('data-n', String(a.length));")
        XCTAssertTrue(result.diagnostics.contains { $0.contains("RangeError") || $0.contains("uncaught") }, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Real article body"))
    }

    func testHugePadIsBoundedNotCrash() async throws {
        let start = Date()
        let result = await render("document.body.setAttribute('data-p', String('x'.padStart(1e15).length));")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, "pad must be bounded")
        XCTAssertTrue(result.html.contains("Real article body"))
    }

    func testLegitimateAllocationsStillWork() async throws {
        let result = await render("""
            document.body.setAttribute('data-r', 'ab'.repeat(3));
            document.body.setAttribute('data-a', String(new Array(5).length));
            document.body.setAttribute('data-p', 'x'.padStart(4, '0'));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-r="ababab""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-a="5""#))
        XCTAssertTrue(result.html.contains(#"data-p="000x""#))
    }
}

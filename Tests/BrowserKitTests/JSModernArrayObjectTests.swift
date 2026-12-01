// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Newer built-ins a probe found missing: Object.hasOwn, the ES2023 immutable
/// array methods (toSorted/toReversed/with/toSpliced), and a fix to
/// Array.includes honoring its fromIndex argument.
final class JSModernArrayObjectTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testObjectHasOwn() async throws {
        let r = await value("Object.hasOwn({a:1}, 'a') + ',' + Object.hasOwn({a:1}, 'b')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"true,false\""), r.html)
    }

    func testIncludesFromIndex() async throws {
        // 1 is at index 0, so includes(1, 1) searches [2,3] and is false.
        let r = await value("[1,2,3].includes(1,1) + ',' + [1,2,3].includes(3,1) + ',' + [1,2,3].includes(2,-1)")
        XCTAssertTrue(r.html.contains("data-v=\"false,true,false\""), r.html)
    }

    func testToSortedLeavesOriginal() async throws {
        let r = await value("(function(){var a=[3,1,2]; var s=a.toSorted(function(x,y){return x-y;}); return s.join('')+':'+a.join('');})()")
        XCTAssertTrue(r.html.contains("data-v=\"123:312\""), r.html)
    }

    func testToReversed() async throws {
        let r = await value("(function(){var a=[1,2,3]; return a.toReversed().join('')+':'+a.join('');})()")
        XCTAssertTrue(r.html.contains("data-v=\"321:123\""), r.html)
    }

    func testWith() async throws {
        let r = await value("(function(){var a=[1,2,3]; return a.with(1,9).join('')+':'+a.join('');})()")
        XCTAssertTrue(r.html.contains("data-v=\"193:123\""), r.html)
    }

    func testWithNegativeIndex() async throws {
        let r = await value("[1,2,3].with(-1,9).join('')")
        XCTAssertTrue(r.html.contains("data-v=\"129\""), r.html)
    }

    func testToSpliced() async throws {
        let r = await value("(function(){var a=[1,2,3,4]; return a.toSpliced(1,2,'x').join('')+':'+a.join('');})()")
        XCTAssertTrue(r.html.contains("data-v=\"1x4:1234\""), r.html)
    }
}

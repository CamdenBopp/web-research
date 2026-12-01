// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Promise.race and Promise.any, used for first-wins / fallback fetches. This tier
/// drives promises eagerly, so race takes the first input in order and any takes
/// the first fulfillment.
final class JSPromiseCombinatorTests: XCTestCase {
    private func render(_ body: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"app\"></div><script>\(body)</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func app(_ html: String) -> String {
        guard let range = html.range(of: "<div id=\"app\">"),
              let end = html.range(of: "</div>", range: range.upperBound..<html.endIndex) else { return "" }
        return String(html[range.upperBound..<end.lowerBound])
    }

    func testRaceTakesFirst() async throws {
        let r = await render("Promise.race([Promise.resolve('fast'), Promise.resolve('slow')]).then(v => { document.getElementById('app').textContent = v; });")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(app(r.html), "fast", r.html)
    }

    func testRaceRejectsIfFirstRejects() async throws {
        let r = await render("Promise.race([Promise.reject(new Error('boom')), Promise.resolve('ok')]).catch(e => { document.getElementById('app').textContent = 'caught:' + e.message; });")
        XCTAssertEqual(app(r.html), "caught:boom", r.html)
    }

    func testAnyTakesFirstFulfilled() async throws {
        let r = await render("Promise.any([Promise.reject('no'), Promise.resolve('yes'), Promise.resolve('also')]).then(v => { document.getElementById('app').textContent = v; });")
        XCTAssertTrue(r.diagnostics.isEmpty, "unexpected diagnostics: \(r.diagnostics)")
        XCTAssertEqual(app(r.html), "yes", r.html)
    }

    func testAnyRejectsWhenAllReject() async throws {
        let r = await render("Promise.any([Promise.reject('a'), Promise.reject('b')]).catch(e => { document.getElementById('app').textContent = e.message; });")
        XCTAssertTrue(app(r.html).contains("All promises were rejected"), r.html)
    }
}

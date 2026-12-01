// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// clearTimeout / clearInterval now actually cancel a pending callback (they were
/// no-ops), so a cancelled render doesn't run and a debounce loop doesn't queue
/// every callback and burn the event-loop budget.
final class JSClearTimerTests: XCTestCase {
    private func app(_ html: String) -> String {
        guard let range = html.range(of: "<div id=\"app\">"),
              let end = html.range(of: "</div>", range: range.upperBound..<html.endIndex) else { return "" }
        return String(html[range.upperBound..<end.lowerBound])
    }
    private func render(_ script: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"app\">initial</div><script>\(script)</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testClearedTimeoutDoesNotRun() async throws {
        let r = await render("var id = setTimeout(function(){ document.getElementById('app').textContent = 'ran'; }, 0); clearTimeout(id);")
        XCTAssertEqual(app(r.html), "initial", "cleared callback must not run:\n\(r.html)")
    }

    func testUnclearedTimeoutStillRuns() async throws {
        let r = await render("setTimeout(function(){ document.getElementById('app').textContent = 'ran'; }, 0);")
        XCTAssertEqual(app(r.html), "ran", r.html)
    }

    func testDebounceKeepsOnlyLast() async throws {
        // Classic debounce: each schedule cancels the previous; only the last fires.
        let r = await render("""
            var id;
            ['a', 'b', 'c'].forEach(function (label) {
                clearTimeout(id);
                id = setTimeout(function(){ document.getElementById('app').textContent = 'final:' + label; }, 0);
            });
        """)
        XCTAssertEqual(app(r.html), "final:c", r.html)
    }

    func testClearOneOfTwoTimers() async throws {
        let r = await render("""
            var a = setTimeout(function(){ document.getElementById('app').textContent = 'A'; }, 0);
            setTimeout(function(){ document.getElementById('app').textContent = 'B'; }, 0);
            clearTimeout(a);
        """)
        // A is cancelled; only B runs.
        XCTAssertEqual(app(r.html), "B", r.html)
    }
}

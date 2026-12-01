// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Bounded work: a runaway script must fail loud and promptly, never hang or crash,
/// and static content on the page must still survive.
final class JSLimitsTests: XCTestCase {
    private let url = URL(string: "https://example.com/")!
    private let article = "<article><h1>Real Content Here</h1><p>" +
        String(repeating: "This static article text is present in the HTML and must survive even when a sibling script runs away, because the runaway is bounded and its failure is only a diagnostic. ", count: 3) +
        "</p></article>"

    func testInfiniteLoopIsBoundedAndContentSurvives() async throws {
        let html = "<html><body>\(article)<script>while (true) { const x = 1; }</script></body></html>"
        let limits = EvaluationLimits(maxSteps: 50_000, maxDuration: 2.0)
        let start = Date()
        let result = await JSRenderer.render(html: html, url: url, transport: nil, limits: limits)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, "runaway loop should abort promptly")
        XCTAssertTrue(result.diagnostics.contains { $0.contains("budget") || $0.contains("limit") },
                      "expected a budget diagnostic, got: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Real Content Here"), "static content must survive")
    }

    func testInfiniteRecursionFailsLoudNotCrash() async throws {
        let html = "<html><body>\(article)<script>function f() { return f(); } f();</script></body></html>"
        let result = await JSRenderer.render(html: html, url: url, transport: nil,
                                             limits: EvaluationLimits(maxSteps: 5_000_000, maxDuration: 3.0))
        // The call-depth guard must trip before the native stack overflows.
        XCTAssertTrue(result.diagnostics.contains { $0.contains("call depth") || $0.contains("limit") || $0.contains("budget") },
                      "expected a call-depth diagnostic, got: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Real Content Here"))
    }

    func testDeepButFiniteRecursionStillWorks() async throws {
        // Well under the depth cap: a legitimate recursive sum must still compute.
        let html = """
        <html><body>
        <script>
            function sum(n) { return n <= 0 ? 0 : n + sum(n - 1); }
            document.body.setAttribute('data-sum', String(sum(500)));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: url, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-sum="125250""#), result.html)  // 500*501/2
    }
}

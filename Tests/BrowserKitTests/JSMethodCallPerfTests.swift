// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A method call must not depend on the size of its receiver. Building the error
/// message eagerly ran `describe(receiver)` — serializing the whole receiver — on
/// every call, so `a.push(x)` in a loop was O(n²) and a large build blew the time
/// budget. The completion (correct result, no limit diagnostic) proves it is linear.
final class JSMethodCallPerfTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testLargeArrayPushBuildCompletes() async throws {
        // 50k pushes: O(n) now (was O(n²), timed out at ~10k).
        let r = await value("(function(){ var a = []; for (var i = 0; i < 50000; i++) { a.push(i); } return a.length; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "should not hit the time budget: \(r.diagnostics)")
        XCTAssertEqual(v(r.html), "50000", r.html)
    }

    func testRepeatedMethodCallsOnGrowingReceiver() async throws {
        // Method call whose receiver grows — must not re-serialize it each call.
        let r = await value("(function(){ var a = []; for (var i = 0; i < 20000; i++) { a.push(i); a.indexOf(0); } return a.length; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "20000", r.html)
    }
}

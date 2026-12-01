// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// An uncaught error names the function frames it unwound through, innermost
/// first. In a real (named) script that turns an opaque "X is not a function" or
/// "cannot read Y of undefined" into something locatable, and it survives across
/// the async boundary (a throw inside a setTimeout callback keeps its frames).
final class JSErrorStackTests: XCTestCase {
    private func diagnostics(_ body: String) async -> [String] {
        let html = "<html><body><script>\(body)</script></body></html>"
        return await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil).diagnostics
    }

    func testUncaughtErrorNamesTheFrames() async throws {
        let d = await diagnostics("function inner(){ var x; return x.y; } function middle(){ return inner(); } function outer(){ return middle(); } outer();")
        XCTAssertTrue(d.contains { $0.contains("reading 'y'") && $0.contains("[in inner ← middle ← outer]") }, "\(d)")
    }

    func testStackIsInnermostFirst() async throws {
        let d = await diagnostics("function a(){ return notDefinedFn(); } function b(){ return a(); } b();")
        // notDefinedFn is undefined → "not a function", raised in a, unwinding through b.
        XCTAssertTrue(d.contains { $0.contains("[in a ← b]") }, "\(d)")
    }

    func testStackSurvivesAsyncBoundary() async throws {
        let d = await diagnostics("function boom(){ var o; return o.z; } setTimeout(function(){ boom(); }, 0);")
        // The throw happens in a setTimeout callback; the frame (`boom`) still rides
        // out with the error, tagged as an async task.
        XCTAssertTrue(d.contains { $0.contains("in async task:") && $0.contains("[in boom") }, "\(d)")
    }
}

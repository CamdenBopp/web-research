// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Crash-safety for this session's new built-ins. Hostile inputs must never trap
/// (Int(hugeDouble) crashes) or hang; an infinite generator must fail loud via the
/// step budget. Each test asserts the render returns — a trap would abort the
/// process, so merely completing is the guarantee, plus specific checks.
final class JSNewBuiltinsCrashSafetyTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        let html = "<html><body><div id=\"o\"></div><script>\(script)</script></body></html>"
        return await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
    }

    func testHugeFiniteIndicesDoNotTrap() async throws {
        // Each of these previously trapped in Int(Double) for a huge finite value.
        _ = await render("[1,2,3].includes(2, 1e300);")
        _ = await render("[1,2,3].toSpliced(0, -1e300, 'x');")
        _ = await render("try { [1,2,3].with(1e300, 9); } catch(e) {}")
        _ = await render("(1e300).toExponential(1e300);")
        _ = await render("'abc'.at(1e300); 'abc'.at(-1e300);")
        // Reaching here means none of them aborted the process.
        XCTAssertTrue(true)
    }

    func testInfiniteGeneratorFailsLoud() async throws {
        let r = await render("function* g(){ while(true){ yield 1; } } var a = [...g()]; document.getElementById('o').textContent = 'len' + a.length;")
        XCTAssertTrue(r.diagnostics.contains { $0.contains("step budget") || $0.contains("limit exceeded") },
                      "an infinite generator must fail loud, not hang: \(r.diagnostics)")
    }

    func testInfiniteYieldDelegationFailsLoud() async throws {
        let r = await render("function* inf(){ while(true) yield 1; } function* g(){ yield* inf(); } var a = [...g()];")
        XCTAssertTrue(r.diagnostics.contains { $0.contains("step budget") || $0.contains("limit exceeded") }, "\(r.diagnostics)")
    }

    func testHugeArrayFromIsBoundedNotHang() async throws {
        // Capped at 1,000,000; must complete (not OOM/hang) and not crash.
        let r = await render("var a = Array.from({length: 1e9}); document.getElementById('o').textContent = 'built';")
        XCTAssertFalse(r.html.isEmpty)
    }
}

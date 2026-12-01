// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A computed get/set on undefined names the key in its TypeError, matching the
/// dotted-access errors. Without the key, tracing which `x[k]` failed in a large
/// minified bundle is guesswork (this is exactly what Alpine.js debugging needed).
final class JSIndexErrorTests: XCTestCase {
    private func diagnostics(_ body: String) async -> [String] {
        let html = "<html><body><script>\(body)</script></body></html>"
        return await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil).diagnostics
    }

    func testComputedSetOnUndefinedNamesKey() async throws {
        let d = await diagnostics("var x; var k = 'keys'; x[k] = 1;")
        XCTAssertTrue(d.contains { $0.contains("Cannot set properties of undefined") && $0.contains("setting 'keys'") }, "\(d)")
    }

    func testComputedGetOnUndefinedNamesKey() async throws {
        let d = await diagnostics("var x; var k = 'size'; var y = x[k];")
        XCTAssertTrue(d.contains { $0.contains("Cannot read properties of undefined") && $0.contains("reading 'size'") }, "\(d)")
    }
}

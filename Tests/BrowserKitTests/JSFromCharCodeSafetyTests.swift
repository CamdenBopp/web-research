// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `String.fromCharCode` applies ToUint16 to each code. A huge or non-finite code
/// must not trap `UInt32(Double)` — it bit-truncates and masks to 16 bits instead.
final class JSFromCharCodeSafetyTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testNormalCharCodes() async throws {
        let r = await value("String.fromCharCode(72, 105)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "Hi", r.html)
    }

    func testHugeCodeDoesNotTrap() async throws {
        // 1e12 would trap UInt32(Double); ToUint16 keeps only the low 16 bits.
        let r = await value("String.fromCharCode(1e12).length")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1", r.html)
    }

    func testWrapsToLow16Bits() async throws {
        // 65 + 65536 wraps to 'A'.
        let r = await value("String.fromCharCode(65 + 65536)")
        XCTAssertEqual(v(r.html), "A", r.html)
    }
}

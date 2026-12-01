// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `+` follows JS ToPrimitive-then-decide: if either operand's primitive is a
/// string, concatenate. Arrays/objects/dates ToPrimitive to strings, so
/// `[1,2] + [3,4]` is "1,23,4" and `[] + 5` is "5" — not NaN. Purely numeric
/// operands still add.
final class JSPlusCoercionTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testArrayPlusArrayConcatenates() async throws {
        let r = await value("[1, 2] + [3, 4]")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1,23,4", r.html)
    }

    func testArrayPlusNumberConcatenates() async throws {
        let r = await value("[] + 5")
        XCTAssertEqual(v(r.html), "5", r.html)
    }

    func testObjectPlusStringConcatenates() async throws {
        let r = await value("({ a: 1 }) + ''")
        XCTAssertEqual(v(r.html), "[object Object]", r.html)
    }

    func testNumericAdditionUnaffected() async throws {
        let r = await value("1 + 2 + 3")
        XCTAssertEqual(v(r.html), "6", r.html)
    }
}

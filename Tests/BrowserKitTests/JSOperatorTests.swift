// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `instanceof`, `in`, and the bitwise/shift/exponent operators — all previously
/// unparseable or unimplemented, common in real type checks and math.
final class JSOperatorTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body><script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testInstanceof() async throws {
        let result = await render("""
            class Animal {}
            class Dog extends Animal {}
            const checks = [
                [] instanceof Array,
                ({}) instanceof Object,
                new Error('x') instanceof Error,
                new TypeError('x') instanceof Error,
                new TypeError('x') instanceof RangeError,
                new Dog() instanceof Dog,
                new Dog() instanceof Animal,
                new Animal() instanceof Dog
            ];
            document.body.setAttribute('data-i', checks.map(b => b ? '1' : '0').join(''));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        // Array✓ Object✓ Error✓ TypeError-is-Error✓ TypeError-is-RangeError✗ Dog✓ Animal✓ Animal-is-Dog✗
        XCTAssertTrue(result.html.contains(#"data-i="11110110""#), result.html)
    }

    func testInOperator() async throws {
        let result = await render("""
            const obj = { a: 1, b: undefined };
            const arr = ['x', 'y'];
            const checks = ['a' in obj, 'b' in obj, 'c' in obj, 0 in arr, 2 in arr, 'length' in arr];
            document.body.setAttribute('data-in', checks.map(b => b ? '1' : '0').join(''));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-in="110101""#), result.html)  // a✓ b✓(present, even if undefined) c✗ 0✓ 2✗ length✓
    }

    func testBitwiseShiftExponent() async throws {
        let result = await render("""
            document.body.setAttribute('data-and', String(5 & 3));
            document.body.setAttribute('data-or', String(5 | 2));
            document.body.setAttribute('data-xor', String(5 ^ 1));
            document.body.setAttribute('data-shl', String(1 << 4));
            document.body.setAttribute('data-shr', String(256 >> 2));
            document.body.setAttribute('data-pow', String(2 ** 10));
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-and="1""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-or="7""#))
        XCTAssertTrue(result.html.contains(#"data-xor="4""#))
        XCTAssertTrue(result.html.contains(#"data-shl="16""#))
        XCTAssertTrue(result.html.contains(#"data-shr="64""#))
        XCTAssertTrue(result.html.contains(#"data-pow="1024""#))
    }
}

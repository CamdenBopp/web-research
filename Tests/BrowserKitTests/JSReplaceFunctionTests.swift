// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `String.replace`/`replaceAll` with a function replacer — a common text-transform
/// idiom that previously coerced the function to a string and substituted that.
final class JSReplaceFunctionTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body><script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testRegexFunctionReplacerGlobal() async throws {
        let result = await render("""
            const out = 'a1 b2 c3'.replace(/([a-z])(\\d)/g, (m, letter, digit) => letter.toUpperCase() + digit);
            document.body.setAttribute('data-out', out);
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-out="A1 B2 C3""#), result.html)
    }

    func testRegexFunctionReplacerWithOffset() async throws {
        let result = await render("""
            const out = 'xxx'.replace(/x/g, (m, offset) => String(offset));
            document.body.setAttribute('data-out', out);
        """)
        XCTAssertTrue(result.html.contains(#"data-out="012""#), result.html)
    }

    func testStringNeedleFunctionReplacer() async throws {
        let result = await render("""
            const first = 'foo foo'.replace('foo', () => 'bar');
            const every = 'foo foo'.replaceAll('foo', (m) => m.toUpperCase());
            document.body.setAttribute('data-first', first);
            document.body.setAttribute('data-every', every);
        """)
        XCTAssertTrue(result.html.contains(#"data-first="bar foo""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-every="FOO FOO""#))
    }

    func testTemplateReplacerStillWorks() async throws {
        let result = await render("""
            document.body.setAttribute('data-t', 'John Smith'.replace(/(\\w+) (\\w+)/, '$2 $1'));
        """)
        XCTAssertTrue(result.html.contains(#"data-t="Smith John""#), result.html)
    }
}

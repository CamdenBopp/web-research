// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Internal errors are Error-shaped, so ordinary `catch (e) { … e.message … }`
/// error handling works (they used to be bare strings, giving e.message ===
/// undefined and String(e) === "[object Object]").
final class JSErrorShapeTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body><script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testCaughtInternalErrorHasNameAndMessage() async throws {
        let result = await render("""
            function probe(fn) { try { fn(); return 'no-throw'; } catch (e) { return e.name + '|' + e.message; } }
            document.body.setAttribute('data-null', probe(() => { const x = null; return x.foo; }));
            document.body.setAttribute('data-fn', probe(() => { const y = 5; return y(); }));
            document.body.setAttribute('data-str', probe(() => { const x = null; return x.foo; }).indexOf('undefined') === -1 ? 'has-message' : 'no-message');
        """)
        XCTAssertTrue(result.html.contains(#"data-null="TypeError|Cannot read properties of null"#), result.html)
        XCTAssertTrue(result.html.contains(#"data-fn="TypeError|"#))
        XCTAssertTrue(result.html.contains(#"data-str="has-message""#))
    }

    func testCaughtErrorStringifiesLikeJS() async throws {
        let result = await render("""
            let viaConcat = '', viaMessage = '';
            try { JSON.stringify((() => { const o = {}; o.self = o; return o; })()); }
            catch (e) { viaConcat = '' + e; viaMessage = e.message; }
            document.body.setAttribute('data-concat', viaConcat);   // String(e) → "TypeError: …"
            document.body.setAttribute('data-message', viaMessage);
        """)
        XCTAssertTrue(result.html.contains(#"data-concat="TypeError: Converting circular structure"#), result.html)
        XCTAssertTrue(result.html.contains(#"data-message="Converting circular structure to JSON""#))
    }
}

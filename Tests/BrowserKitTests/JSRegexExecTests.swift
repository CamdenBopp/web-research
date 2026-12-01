// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A global regex's `exec`/`test` track lastIndex, so the classic
/// `while ((m = re.exec(str)))` scan advances and terminates.
final class JSRegexExecTests: XCTestCase {
    private func render(_ script: String) async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body><script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testGlobalExecLoopTerminates() async throws {
        let result = await render("""
            const re = /(\\w)(\\d)/g;
            const out = [];
            let m;
            while ((m = re.exec('a1b2c3')) !== null) { out.push(m[1] + '=' + m[2]); }
            document.body.setAttribute('data-out', out.join(','));
            document.body.setAttribute('data-reset', String(re.lastIndex));   // null match resets to 0
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-out="a=1,b=2,c=3""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-reset="0""#))
    }

    func testNonGlobalExecIsStateless() async throws {
        let result = await render("""
            const re = /\\d/;
            const first = re.exec('a1b2')[0];
            const again = re.exec('a1b2')[0];   // no g → always from 0
            document.body.setAttribute('data-x', first + again);
        """)
        XCTAssertTrue(result.html.contains(#"data-x="11""#), result.html)
    }

    func testLastIndexIsSettable() async throws {
        let result = await render("""
            const re = /x/g;
            re.exec('xxx');           // lastIndex -> 1
            re.lastIndex = 0;          // reset
            const m = re.exec('xxx');
            document.body.setAttribute('data-i', String(re.lastIndex));  // 1 again
        """)
        XCTAssertTrue(result.html.contains(#"data-i="1""#), result.html)
    }
}

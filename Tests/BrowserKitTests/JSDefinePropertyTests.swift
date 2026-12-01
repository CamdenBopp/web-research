// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Object.defineProperty with accessor descriptors (get/set) — the Vue 2 reactivity
/// and computed-property shape.
final class JSDefinePropertyTests: XCTestCase {
    func testAccessorDescriptor() async throws {
        let html = """
        <html><body><script>
            const o = { _v: 1, log: [] };
            Object.defineProperty(o, 'v', {
                get() { o.log.push('get'); return o._v; },
                set(x) { o.log.push('set'); o._v = x * 2; }
            });
            o.v = 5;                 // setter → _v = 10
            const read = o.v;        // getter → 10
            document.body.setAttribute('data-r', String(read));
            document.body.setAttribute('data-log', o.log.join(','));
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://e.com/")!, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-r="10""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-log="set,get""#))
    }
}

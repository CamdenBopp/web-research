// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// htm + preact — the common no-build content-site setup: JSX-like markup written
/// as a tagged template (`html\`<div>${x}</div>\``) that htm compiles to preact
/// `h(...)` calls at runtime, then preact renders. It composes end-to-end through
/// the tier with no extra support, exercising tagged/nested template literals, the
/// spread-collecting `h`, and array children together. (htm.umd.js v3.1.1, Apache-2.0.)
final class JSHtmPreactTests: XCTestCase {
    private func fixture(_ name: String, _ ext: String) throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: ext)
            ?? Bundle.module.url(forResource: name, withExtension: ext)), encoding: .utf8)
    }

    func testHtmPreactRendersTemplate() async throws {
        let preact = try fixture("preact.min", "js")
        let htm = try fixture("htm.umd", "js")
        let app = """
        var h = self.preact.h;
        var html = self.htm.bind(h);
        var title = 'Hello from htm';
        var items = ['one', 'two', 'three'];
        var vnode = html`<article><h1>${title}</h1><ul>${items.map(function(t){ return html`<li>${t}</li>`; })}</ul></article>`;
        self.preact.render(vnode, document.getElementById('app'));
        """
        let doc = "<html><body><div id=\"app\"></div><script>\(preact)</script><script>\(htm)</script><script>\(app)</script></body></html>"
        let r = await JSRenderer.render(html: doc, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        // Assert on the fully rendered markup, which cannot appear in the source.
        XCTAssertTrue(r.html.contains("<article><h1>Hello from htm</h1><ul><li>one</li><li>two</li><li>three</li></ul></article>"), r.html)
    }
}

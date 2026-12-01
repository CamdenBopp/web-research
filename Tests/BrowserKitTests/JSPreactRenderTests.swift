// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// End-to-end: the real preact runtime (vendored `Fixtures/preact.min.js`,
/// v10.19.3, MIT) parses, loads, and renders into our DOM. This is the first
/// mainstream framework to run the whole way through the tier — preact's
/// `render(vnode, container)` is a direct synchronous call, so unlike hyperapp
/// (whose rAF-scheduled render never fires) it produces DOM immediately once two
/// gaps are closed: labeled statements (preact's `n:if` parses) and
/// `Promise.prototype.then` (preact binds it at load to build its scheduler).
final class JSPreactRenderTests: XCTestCase {
    private func preactSource() throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/preact.min", withExtension: "js")
            ?? Bundle.module.url(forResource: "preact.min", withExtension: "js"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func render(app: String) async throws -> (html: String, diagnostics: [String]) {
        let src = try preactSource()
        let html = """
        <html><body><div id="app"></div><script>\(src)</script><script>\(app)</script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    /// The exact scheduler idiom from preact's source:
    /// `r = Promise.prototype.then.bind(Promise.resolve())`, then `r(callback)`.
    /// Without `Promise.prototype` this threw at load and aborted the bundle.
    func testPromisePrototypeThenBindSchedulesMicrotask() async throws {
        let html = """
        <html><body><div id="o"></div><script>
          var mark = document.getElementById('o');
          var scheduler = Promise.prototype.then.bind(Promise.resolve());
          mark.setAttribute('data-type', typeof scheduler);
          scheduler(function(){ mark.setAttribute('data-ran', 'yes'); });
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-type=\"function\""), r.html)
        XCTAssertTrue(r.html.contains("data-ran=\"yes\""), r.html) // the bound then ran the callback as a microtask
    }

    func testPreactRendersStaticElement() async throws {
        let r = try await render(app: """
        var P = self.preact;
        P.render(P.h('h1', { class: 'title' }, 'Hello from preact'), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        // Assert on rendered markup, which cannot appear in the script source
        // (the source builds it with h('h1', {class:'title'}, …), not as a tag).
        XCTAssertTrue(r.html.contains("<h1 class=\"title\">Hello from preact</h1>"), r.html)
    }

    func testPreactRendersFunctionComponentWithChildren() async throws {
        let r = try await render(app: """
        var P = self.preact, h = P.h;
        function List(props) {
          return h('ul', { id: 'items' }, props.items.map(function(t){ return h('li', null, t); }));
        }
        P.render(h(List, { items: ['alpha', 'beta', 'gamma'] }), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<ul id=\"items\">"), r.html)
        XCTAssertTrue(r.html.contains("<li>alpha</li>"), r.html)
        XCTAssertTrue(r.html.contains("<li>beta</li>"), r.html)
        XCTAssertTrue(r.html.contains("<li>gamma</li>"), r.html)
    }
}

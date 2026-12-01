// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// preact isn't a one-shape fluke: the patterns real content SPAs actually use all
/// render through the tier — Fragments, nested component composition, conditional
/// (ternary/null) children, keyed lists, and mixed text/value children. Each
/// asserts on rendered markup, which cannot appear in the script source.
final class JSPreactShapesTests: XCTestCase {
    private func preactSource() throws -> String {
        try String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "Fixtures/preact.min", withExtension: "js")
            ?? Bundle.module.url(forResource: "preact.min", withExtension: "js")), encoding: .utf8)
    }
    private func render(_ app: String) async throws -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"app\"></div><script>\(try preactSource())</script><script>\(app)</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testFragmentRendersChildrenWithoutWrapper() async throws {
        let r = try await render("""
        var h = self.preact.h, F = self.preact.Fragment;
        self.preact.render(h(F, null, h('h2', null, 'A'), h('h2', null, 'B')), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<div id=\"app\"><h2>A</h2><h2>B</h2></div>"), r.html)
    }

    func testNestedComponentComposition() async throws {
        let r = try await render("""
        var h = self.preact.h;
        function Inner(p){ return h('span', { class: 'in' }, p.text); }
        function Outer(){ return h('div', { class: 'out' }, h(Inner, { text: 'DEEP' })); }
        self.preact.render(h(Outer, null), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<div class=\"out\"><span class=\"in\">DEEP</span></div>"), r.html)
    }

    func testConditionalAndNullChildren() async throws {
        let r = try await render("""
        var h = self.preact.h;
        function C(p){ return h('div', null, p.show ? h('p', null, 'YES') : null, 'tail'); }
        self.preact.render(h(C, { show: true }), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<div><p>YES</p>tail</div>"), r.html) // null child produces nothing
    }

    func testKeyedList() async throws {
        let r = try await render("""
        var h = self.preact.h;
        var items = [{ id: 1, t: 'one' }, { id: 2, t: 'two' }];
        self.preact.render(h('ul', null, items.map(function(i){ return h('li', { key: i.id }, i.t); })), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<ul><li>one</li><li>two</li></ul>"), r.html)
        XCTAssertFalse(r.html.contains("key=\"1\""), "the key prop must not leak into markup: \(r.html)")
    }

    func testMixedTextAndValueChildren() async throws {
        let r = try await render("""
        var h = self.preact.h; var n = 3;
        self.preact.render(h('p', null, 'count: ', n, ' items'), document.getElementById('app'));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<p>count: 3 items</p>"), r.html)
    }
}

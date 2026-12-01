// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A bare identifier that isn't in scope falls back to a property of the global
/// object, so a UMD bundle's `global.Name = factory()` (global === window) is
/// readable later as a bare `Name` — the way it resolves in a real browser.
final class JSGlobalObjectTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>\(expr)</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testWindowPropertyReadableAsBareGlobal() async throws {
        let r = await value("""
        window.MyLib = { greet: function(){ return 'hi'; } };
        document.getElementById('o').setAttribute('data-v', MyLib.greet());
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "hi", r.html)
    }

    func testUmdThisAssignmentReadableAsBareGlobal() async throws {
        // The UMD idiom: (function(g){ g.Name = factory(); })(this) — `this` at the
        // top level is the global object — then a later script reads bare `Name`.
        let r = await value("""
        (function(g){ g.Widget = { v: 42 }; })(this);
        document.getElementById('o').setAttribute('data-v', String(Widget.v));
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "42", r.html)
    }

    func testTypeofResolvesGlobalObjectProperties() async throws {
        // `typeof SomeGlobal !== 'undefined'` feature-detection guards must see a
        // global set via window; a truly-undeclared name is still "undefined".
        let r = await value("""
        window.MyGlobal = { x: 1 };
        var probe = [typeof MyGlobal, typeof NotDeclaredAnywhere, (typeof MyGlobal !== 'undefined' ? 'seen' : 'missed')].join('|');
        document.getElementById('o').setAttribute('data-v', probe);
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "object|undefined|seen", r.html)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Setting a property on a function value — X.prototype, static methods, config
/// flags — must persist (it was a no-op, silently breaking constructors and any
/// framework that assigns onto functions).
final class JSFunctionPropertyTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testStaticPropertyOnFunction() async throws {
        let r = await value("(function(){ function F(){} F.version = '2.0'; return F.version; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2.0", r.html)
    }

    func testAssignPrototypeThenAddMethod() async throws {
        // The exact shape mithril used: X.prototype = Object.create(null); X.prototype.m = …
        let r = await value("""
            (function () {
                function X(){}
                X.prototype = Object.create(null);
                X.prototype.greet = function(){ return 'hi'; };
                var x = new X();
                return x.greet();
            })()
        """)
        XCTAssertEqual(v(r.html), "hi", r.html)
    }

    func testPrototypeMethodViaNew() async throws {
        let r = await value("(function(){ function Counter(n){ this.n = n; } Counter.prototype.inc = function(){ return ++this.n; }; var c = new Counter(5); return c.inc() + ',' + c.inc(); })()")
        XCTAssertEqual(v(r.html), "6,7", r.html)
    }
}

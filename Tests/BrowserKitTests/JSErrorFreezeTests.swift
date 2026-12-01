// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round-11 fixes: a custom error class's super(message) sets this.message,
/// Error `cause`, and a real Object.freeze / isFrozen.
final class JSErrorFreezeTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testCustomErrorClassMessage() async throws {
        let r = await value("""
            (function () {
                class ApiError extends Error {
                    constructor(m) { super(m); this.name = 'ApiError'; }
                }
                try { throw new ApiError('not found'); }
                catch (e) { return e.name + ':' + e.message; }
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"ApiError:not found\""), r.html)
    }

    func testErrorCause() async throws {
        let r = await value("(function(){ try { throw new Error('wrapper', {cause: 'root'}); } catch(e){ return e.cause; } })()")
        XCTAssertTrue(r.html.contains("data-v=\"root\""), r.html)
    }

    func testObjectFreezePreventsWrite() async throws {
        let r = await value("(function(){ var o = Object.freeze({a: 1}); o.a = 2; return o.a + ':' + Object.isFrozen(o); })()")
        XCTAssertTrue(r.html.contains("data-v=\"1:true\""), r.html)
    }

    func testUnfrozenIsNotFrozen() async throws {
        let r = await value("Object.isFrozen({a:1})")
        XCTAssertTrue(r.html.contains("data-v=\"false\""), r.html)
    }

    func testCustomErrorInstanceof() async throws {
        // A custom error subclass is instanceof both its own class and Error.
        let r = await value("""
            (function () {
                class E extends Error { constructor(m){ super(m); } }
                var e = new E('x');
                return String(e instanceof E) + ',' + String(e instanceof Error);
            })()
        """)
        XCTAssertTrue(r.html.contains("data-v=\"true,true\""), r.html)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Generator function declarations (`function* g() { yield … }`), run eagerly:
/// calling one materializes its yields into an array, which covers the render
/// patterns that consume a generator — spread, for-of, Array.from. Lazy/infinite
/// generators aren't modeled (an infinite one hits the step budget and fails loud).
final class JSGeneratorTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testSpreadOfGenerator() async throws {
        let r = await value("""
            (function () {
                function* nums() { yield 1; yield 2; yield 3; }
                return [...nums()].join(',');
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"1,2,3\""), r.html)
    }

    func testForOfGenerator() async throws {
        let r = await value("""
            (function () {
                function* range(n) { for (var i = 0; i < n; i++) { yield i * 10; } }
                var sum = 0;
                for (var v of range(4)) { sum += v; }
                return sum;
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"60\""), r.html) // 0+10+20+30
    }

    func testYieldDelegation() async throws {
        let r = await value("""
            (function () {
                function* inner() { yield 'b'; yield 'c'; }
                function* outer() { yield 'a'; yield* inner(); yield 'd'; }
                return [...outer()].join('');
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"abcd\""), r.html)
    }

    func testGeneratorWithArrayFrom() async throws {
        let r = await value("""
            (function () {
                function* squares(n) { for (var i = 1; i <= n; i++) { yield i * i; } }
                return Array.from(squares(4)).join('-');
            })()
        """)
        XCTAssertTrue(r.html.contains("data-v=\"1-4-9-16\""), r.html)
    }

    /// `yield` remains a plain identifier outside a generator.
    func testYieldIsIdentifierOutsideGenerator() async throws {
        let r = await value("(function () { var yield = 5; return yield + 1; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"6\""), r.html)
    }

    func testGeneratorDrivesRender() async throws {
        let html = """
        <html><body><ul id="list"></ul>
        <script>
            function* items() {
                yield 'Alpha';
                yield 'Beta';
                yield 'Gamma';
            }
            document.getElementById('list').innerHTML =
                [...items()].map(t => `<li>${t}</li>`).join('');
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("<li>Alpha</li><li>Beta</li><li>Gamma</li>"), result.html)
    }
}

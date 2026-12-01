// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Objects with a custom [Symbol.iterator]() are iterable via spread, for-of, and
/// Array.from, bounded so an endless iterator fails loud instead of hanging. Uses
/// the method shorthand (which binds `this`) and closure factories; a
/// `function(){ this }` expression lexicalizes `this`, a separate pre-existing note.
final class JSCustomIteratorTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testSpreadCustomIterableClosure() async throws {
        let r = await value("""
            (function () {
                var items = [10, 20, 30];
                var obj = {};
                obj[Symbol.iterator] = function () {
                    var i = 0;
                    return { next: function () {
                        return i < items.length ? { value: items[i++], done: false } : { value: undefined, done: true };
                    } };
                };
                return [...obj].join(',');
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "10,20,30", r.html)
    }

    func testForOfCustomRangeMethodShorthand() async throws {
        let r = await value("""
            (function () {
                var range = {
                    from: 1, to: 4,
                    [Symbol.iterator]() {
                        var current = this.from, last = this.to;
                        return { next() { return current <= last ? { value: current++, done: false } : { done: true }; } };
                    }
                };
                var sum = 0;
                for (var n of range) { sum += n; }
                return sum;
            })()
        """)
        XCTAssertEqual(v(r.html), "10", r.html)
    }

    func testCustomIterableViaArrayFrom() async throws {
        let r = await value("""
            (function () {
                var chars = ['a', 'b', 'c'];
                var obj = {};
                obj[Symbol.iterator] = function () {
                    var i = 0;
                    return { next: function () { return i < chars.length ? { value: chars[i++], done: false } : { done: true }; } };
                };
                return Array.from(obj).join('-');
            })()
        """)
        XCTAssertEqual(v(r.html), "a-b-c", r.html)
    }

    func testInfiniteCustomIteratorFailsLoud() async throws {
        // A tight step budget so the bounded drain fails loud fast (not the 2M default).
        var limits = EvaluationLimits()
        limits.maxSteps = 20_000
        let html = """
        <html><body><div id="o"></div><script>
            var endless = { [Symbol.iterator]() { return { next() { return { value: 1, done: false }; } }; } };
            var a = [...endless];
            document.getElementById('o').textContent = 'len' + a.length;
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil, limits: limits)
        XCTAssertTrue(r.diagnostics.contains { $0.contains("step budget") || $0.contains("limit exceeded") || $0.contains("iterator length") },
                      "an endless iterator must fail loud, not hang: \(r.diagnostics)")
    }
}

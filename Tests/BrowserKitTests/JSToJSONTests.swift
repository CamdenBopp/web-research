// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `JSON.stringify` honors an object's `toJSON()` (custom serialization — models,
/// moment-like values), at any depth, while leaving plain objects and the
/// cycle guard unchanged.
final class JSToJSONTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', \(expr));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testTopLevelToJSON() async throws {
        let r = await value("JSON.stringify({ toJSON: function(){ return 'custom'; } })")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "&quot;custom&quot;", r.html) // serialized JSON string "custom"
    }

    func testNestedToJSON() async throws {
        let r = await value("JSON.stringify({ a: 1, nested: { toJSON: function(){ return [1, 2, 3]; } } })")
        XCTAssertEqual(v(r.html), "{&quot;a&quot;:1,&quot;nested&quot;:[1,2,3]}", r.html)
    }

    func testPlainObjectUnaffected() async throws {
        let r = await value("JSON.stringify({ a: 1, b: 2 })")
        XCTAssertEqual(v(r.html), "{&quot;a&quot;:1,&quot;b&quot;:2}", r.html)
    }

    func testCycleStillThrows() async throws {
        let r = await value("(function(){ var o = { x: 1 }; o.self = o; try { JSON.stringify(o); return 'no-throw'; } catch(e){ return e.name; } })()")
        XCTAssertEqual(v(r.html), "TypeError", r.html)
    }
}

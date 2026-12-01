// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Built-in constructor prototypes expose their methods as receiver-generic natives,
/// so the method-borrowing idioms that fill real scripts (polyfills, libraries,
/// transpiler output) resolve: `Array.prototype.slice.call(arguments, 1)`,
/// `Object.prototype.hasOwnProperty.call(obj, key)`, `Function.prototype.bind.call(fn, …)`.
final class JSPrototypeMethodTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testObjectHasOwnPropertyCall() async throws {
        let present = await value("Object.prototype.hasOwnProperty.call({ x: 1 }, 'x')")
        XCTAssertTrue(present.diagnostics.isEmpty, "\(present.diagnostics)")
        XCTAssertEqual(v(present.html), "true", present.html)
        let absent = await value("Object.prototype.hasOwnProperty.call({ x: 1 }, 'y')")
        XCTAssertEqual(v(absent.html), "false", absent.html)
    }

    func testArraySliceCall() async throws {
        let r = await value("Array.prototype.slice.call([1, 2, 3, 4], 1).join(',')")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2,3,4", r.html)
    }

    func testArrayMapCallOnArrayLike() async throws {
        // Borrowing map onto `arguments` — the classic array-like conversion.
        let r = await value("(function(){ return Array.prototype.map.call(arguments, function(n){ return n * 2; }).join(','); })(1, 2, 3)")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2,4,6", r.html)
    }

    func testFunctionBindCall() async throws {
        // Function.prototype.bind.call(fn, thisArg, partial) — binds this and a partial arg.
        let r = await value("(function(){ function g(a, b){ return this.base + a + b; } var bound = Function.prototype.bind.call(g, { base: 10 }, 1); return bound(2); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "13", r.html)
    }

    func testNewArrayStillBuildsAnArray() async throws {
        // Regression guard: giving Array a `.prototype` must not make `new Array(n)`
        // route to the generic user-constructor path.
        let r = await value("(function(){ var a = new Array(5); return a.length + ':' + Array.isArray(a); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "5:true", r.html)
    }

    func testObjectToStringTypeTag() async throws {
        // `Object.prototype.toString.call(x)` is the standard type probe — libraries
        // slice out the tag (Reef does `.slice(8, -1)`) to branch on the value's kind.
        let r = await value("""
        (function(){
          var t = function(x){ return Object.prototype.toString.call(x); };
          return [t([]), t({}), t('s'), t(5), t(null), t(undefined), t(function(){})].join('|');
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html),
                       "[object Array]|[object Object]|[object String]|[object Number]|[object Null]|[object Undefined]|[object Function]",
                       r.html)
    }

    func testArrayToStringKeepsJoinBehaviour() async throws {
        // The tag form is specific to Object.prototype.toString; Array keeps its own.
        let r = await value("Array.prototype.toString.call([1, 2, 3])")
        XCTAssertEqual(v(r.html), "1,2,3", r.html)
    }

    func testPlainObjectInheritsHasOwnProperty() async throws {
        // The common direct form `obj.hasOwnProperty(k)` on a bare object literal.
        let r = await value("(function(){ var o = { a: 1 }; return o.hasOwnProperty('a') + ':' + o.hasOwnProperty('b'); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true:false", r.html)
    }

    func testPlainObjectInheritsToString() async throws {
        let r = await value("(function(){ return ({}).toString(); })()")
        XCTAssertEqual(v(r.html), "[object Object]", r.html)
    }

    func testRegExpGlobalAndBorrowedTest() async throws {
        // `RegExp` is a value: constructable, and `RegExp.prototype.test` is borrowable.
        let r = await value("(function(){ var re = new RegExp('\\\\d+'); var t = RegExp.prototype.test; return re.test('a12') + ':' + t.call(/x/, 'axb'); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true:true", r.html)
    }
}

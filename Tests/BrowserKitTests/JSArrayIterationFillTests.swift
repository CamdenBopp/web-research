// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Array fill(value, start, end) and indexOf(x, fromIndex) honor their range/index
/// arguments, and keys()/values()/entries() are iterable — all found via a probe.
final class JSArrayIterationFillTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testFillRange() async throws {
        let r = await value("[1,2,3,4].fill(9,1,3).join(',')")
        XCTAssertEqual(v(r.html), "1,9,9,4", r.html)
    }

    func testFillNegativeRange() async throws {
        let r = await value("[1,2,3,4].fill(0,-2).join(',')")
        XCTAssertEqual(v(r.html), "1,2,0,0", r.html)
    }

    func testFillNoRangeStillFillsAll() async throws {
        let r = await value("[1,2,3].fill(7).join(',')")
        XCTAssertEqual(v(r.html), "7,7,7", r.html)
    }

    func testIndexOfFromIndex() async throws {
        let r = await value("[1,2,1,2].indexOf(2,2) + ',' + [1,2,1,2].indexOf(1,1)")
        XCTAssertEqual(v(r.html), "3,2", r.html)
    }

    func testArrayEntries() async throws {
        let r = await value("[...['a','b','c'].entries()].map(function(e){return e[0]+e[1];}).join(',')")
        XCTAssertEqual(v(r.html), "0a,1b,2c", r.html)
    }

    func testArrayKeysAndValues() async throws {
        let r = await value("[...['x','y'].keys()].join('') + ':' + [...['x','y'].values()].join('')")
        XCTAssertEqual(v(r.html), "01:xy", r.html)
    }

    func testEntriesForOfRender() async throws {
        // for-of over entries() — a common index+value iteration.
        let r = await value("(function(){ var out=[]; for (var e of ['a','b'].entries()) { out.push(e[0]+'='+e[1]); } return out.join(','); })()")
        XCTAssertEqual(v(r.html), "0=a,1=b", r.html)
    }
}

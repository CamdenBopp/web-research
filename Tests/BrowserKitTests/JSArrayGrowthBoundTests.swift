// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Assigning to a pathological sparse index (`a[1e9] = x`) must not densely
/// allocate gigabytes and OOM the host — dense growth is capped at maxAllocation,
/// and the out-of-cap element is dropped. Normal small sparse growth is unaffected.
final class JSArrayGrowthBoundTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testHugeIndexDoesNotAllocate() async throws {
        let r = await value("(function(){ var a = [1]; a[1000000000] = 5; return a.length <= 1; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "true", r.html) // stayed small, no OOM
    }

    func testNormalSparseGrowthWorks() async throws {
        let r = await value("(function(){ var a = []; a[5] = 9; return a.length + ':' + a[5] + ':' + (a[2] === undefined); })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "6:9:true", r.html)
    }

    func testLengthAssignmentIsBounded() async throws {
        // `a.length = 1e12` must not densely allocate terabytes — it caps instead of
        // hanging/OOMing (our arrays aren't sparse).
        let r = await value("(function(){ var a = [1]; a.length = 1e12; return a.length <= 20000000 ? 'bounded' : 'grew'; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "bounded", r.html)
    }

    func testTruncatingLengthStillWorks() async throws {
        let r = await value("(function(){ var a = [1, 2, 3, 4, 5]; a.length = 2; return a.join(','); })()")
        XCTAssertEqual(v(r.html), "1,2", r.html)
    }
}

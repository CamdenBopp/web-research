// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Labeled statements and labeled `break` / `continue` — `outer: for (…) { …
/// break outer }`. Minified bundlers emit these for early exits out of nested
/// loops (preact's diff walker is one), and hand-written code uses them too.
/// The label must jump to the right level: past inner loops and past a `switch`.
final class JSLabeledStatementTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testBreakLabelExitsNestedLoops() async throws {
        let r = await value("""
        (function(){
          var hits = '';
          outer: for (var i = 0; i < 3; i++) {
            for (var j = 0; j < 3; j++) {
              if (i === 1 && j === 1) break outer;
              hits += i + '' + j + ' ';
            }
          }
          return hits.trim();
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "00 01 02 10", r.html) // break outer stops both loops mid-inner
    }

    func testContinueLabelAdvancesOuterLoop() async throws {
        let r = await value("""
        (function(){
          var hits = '';
          outer: for (var i = 0; i < 3; i++) {
            for (var j = 0; j < 3; j++) {
              if (j === 1) continue outer;
              hits += i + '' + j + ' ';
            }
          }
          return hits.trim();
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "00 10 20", r.html) // continue outer skips the rest of the inner loop
    }

    func testPlainBreakInLabeledLoopTargetsInnermost() async throws {
        // A labeled outer loop must not change what an *unlabeled* break targets:
        // it still exits only the innermost loop.
        let r = await value("""
        (function(){
          var hits = '';
          outer: for (var i = 0; i < 2; i++) {
            for (var j = 0; j < 3; j++) {
              if (j === 1) break;
              hits += i + '' + j + ' ';
            }
            hits += 'end' + i + ' ';
          }
          return hits.trim();
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "00 end0 10 end1", r.html)
    }

    func testLabeledBlockBreakSkipsRemainder() async throws {
        let r = await value("""
        (function(){
          var out = 'a';
          blk: {
            out += 'b';
            if (out === 'ab') break blk;
            out += 'c';
          }
          out += 'd';
          return out;
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "abd", r.html) // 'c' is skipped by break blk
    }

    func testContinueLabelFromInnerWhile() async throws {
        let r = await value("""
        (function(){
          var s = '', i = 0;
          loop: while (i < 3) {
            i++;
            var k = 0;
            while (k < 3) {
              k++;
              if (k === 2) continue loop;
              s += i + ':' + k + ' ';
            }
          }
          return s.trim();
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "1:1 2:1 3:1", r.html)
    }

    func testBreakLabelEscapesSwitchAndLoop() async throws {
        // A plain break inside the switch would only end the switch; the label
        // must carry past both the switch and the loop.
        let r = await value("""
        (function(){
          var out = '';
          search: for (var i = 0; i < 5; i++) {
            switch (i) {
              case 2: out += 'found2'; break search;
              default: out += i + ' ';
            }
          }
          out += '|done';
          return out;
        })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "0 1 found2|done", r.html)
    }
}

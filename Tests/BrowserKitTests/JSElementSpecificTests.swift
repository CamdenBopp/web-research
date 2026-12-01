// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Element-specific properties scripts read on content elements: table row/cell
/// collections, select options/value, textarea value, and input.checked.
final class JSElementSpecificTests: XCTestCase {
    private func run(_ body: String, _ read: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body>\(body)<div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(read)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }
    private func v(_ h: String) -> String { h.range(of: "data-v=\"").map { String(h[$0.upperBound...].prefix(while: { $0 != "\"" })) } ?? "?" }

    func testTableRowsAndCells() async throws {
        let r = await run("<table id=\"t\"><tr><td>1</td><td>2</td></tr><tr><td>3</td><td>4</td></tr></table>",
                          "(function(){ var t=document.getElementById('t'); return t.rows.length + ':' + t.rows[0].cells.length + ':' + t.rows[1].cells[1].textContent; })()")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertEqual(v(r.html), "2:2:4", r.html)
    }

    func testTableRowsIterableForRender() async throws {
        // The common pattern: iterate rows/cells to pull tabular content.
        let r = await run("<table id=\"t\"><tr><td>Name</td><td>Age</td></tr><tr><td>Ada</td><td>36</td></tr></table>",
                          "[...document.getElementById('t').rows].map(function(row){ return [...row.cells].map(function(c){return c.textContent;}).join('|'); }).join(' / ')")
        XCTAssertEqual(v(r.html), "Name|Age / Ada|36", r.html)
    }

    func testSelectOptionsAndValue() async throws {
        let r = await run("<select id=\"s\"><option value=\"a\">A</option><option value=\"b\" selected>B</option></select>",
                          "(function(){ var s=document.getElementById('s'); return s.options.length + ':' + s.selectedIndex + ':' + s.value; })()")
        XCTAssertEqual(v(r.html), "2:1:b", r.html)
    }

    func testTextareaValue() async throws {
        let r = await run("<textarea id=\"ta\">line one\nline two</textarea>", "document.getElementById('ta').value.indexOf('line two') >= 0")
        XCTAssertEqual(v(r.html), "true", r.html)
    }

    func testInputCheckedFromAttribute() async throws {
        let r = await run("<input id=\"c\" type=\"checkbox\" checked><input id=\"u\" type=\"checkbox\">",
                          "document.getElementById('c').checked + ',' + document.getElementById('u').checked")
        XCTAssertEqual(v(r.html), "true,false", r.html)
    }

    func testInputCheckedSetByScriptStillWins() async throws {
        let r = await run("<input id=\"c\" type=\"checkbox\">", "(function(){ var c=document.getElementById('c'); c.checked=true; return c.checked; })()")
        XCTAssertEqual(v(r.html), "true", r.html)
    }
}

extension JSElementSpecificTests {
    func testTableBuildingWithInsertRowCell() async throws {
        let html = """
        <html><body><table id="t"><tbody></tbody></table>
        <script>
            var t = document.getElementById('t');
            var data = [['Ada', '36'], ['Alan', '41']];
            data.forEach(function (rowData) {
                var row = t.insertRow();
                rowData.forEach(function (text) {
                    var cell = row.insertCell();
                    cell.textContent = text;
                });
            });
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("<td>Ada</td><td>36</td>"), r.html)
        XCTAssertTrue(r.html.contains("<td>Alan</td><td>41</td>"), r.html)
    }

    func testInsertRowAtIndex() async throws {
        let html = """
        <html><body><table id="t"><tr><td>first</td></tr><tr><td>third</td></tr></table>
        <script>
            var t = document.getElementById('t');
            var row = t.insertRow(1);
            row.insertCell().textContent = 'second';
        </script></body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        // second must land between first and third
        let firstIdx = r.html.range(of: "first")?.lowerBound
        let secondIdx = r.html.range(of: "second")?.lowerBound
        let thirdIdx = r.html.range(of: "third")?.lowerBound
        if let f = firstIdx, let s = secondIdx, let t3 = thirdIdx { XCTAssertTrue(f < s && s < t3, r.html) } else { XCTFail(r.html) }
    }
}

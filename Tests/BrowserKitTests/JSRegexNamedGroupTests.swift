// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Named capture groups ((?<name>…)) expose a match's `.groups` object, and
/// Number.prototype.toExponential formats in scientific notation. Both were found
/// missing by a regex/number probe round.
final class JSRegexNamedGroupTests: XCTestCase {
    private func value(_ expr: String) async -> (html: String, diagnostics: [String]) {
        let html = "<html><body><div id=\"o\"></div><script>document.getElementById('o').setAttribute('data-v', String(\(expr)));</script></body></html>"
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testNamedGroupsFromMatch() async throws {
        let r = await value("""
            (function () {
                var m = '2024-01-15'.match(/(?<year>\\d+)-(?<month>\\d+)-(?<day>\\d+)/);
                return m.groups.year + '/' + m.groups.month + '/' + m.groups.day;
            })()
        """)
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"2024/01/15\""), r.html)
    }

    func testNamedGroupsFromExec() async throws {
        let r = await value("(function(){ var re = /(?<k>\\w+)=(?<v>\\w+)/; var m = re.exec('key=val'); return m.groups.k + ':' + m.groups.v; })()")
        XCTAssertTrue(r.html.contains("data-v=\"key:val\""), r.html)
    }

    func testNamedGroupsInMatchAll() async throws {
        let r = await value("[...'a=1;b=2'.matchAll(/(?<name>\\w)=(?<num>\\d)/g)].map(m => m.groups.name + m.groups.num).join(',')")
        XCTAssertTrue(r.html.contains("data-v=\"a1,b2\""), r.html)
    }

    func testNoNamedGroupsIsUndefined() async throws {
        // A pattern without named groups has groups === undefined (not an object).
        let r = await value("String('ab'.match(/(a)(b)/).groups)")
        XCTAssertTrue(r.html.contains("data-v=\"undefined\""), r.html)
    }

    func testLookbehindNotMistakenForNamedGroup() async throws {
        // (?<=...) is a lookbehind, not a named group.
        let r = await value("'$100'.match(/(?<=\\$)\\d+/)[0]")
        XCTAssertTrue(r.html.contains("data-v=\"100\""), r.html)
    }

    func testToExponential() async throws {
        let r = await value("(12345).toExponential(2)")
        XCTAssertTrue(r.html.contains("data-v=\"1.23e+04\""), r.html)
    }
}

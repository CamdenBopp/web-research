// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The `:scope` pseudo-class refers to the element a query is run on, so
/// `container.querySelectorAll(':scope > .row')` selects only direct-child rows —
/// a common component idiom. Previously `:scope` was consumed and ignored, so the
/// query matched too broadly (or, with a leading combinator, nothing).
final class JSScopeSelectorTests: XCTestCase {
    private func value(_ setup: String) async -> (html: String, diagnostics: [String]) {
        let html = """
        <html><body><div id="o"></div>
        <div id="box">
          <p class="row">direct 1</p>
          <p class="row">direct 2</p>
          <section><p class="row">nested</p></section>
        </div>
        <script>var box=document.getElementById('box'); document.getElementById('o').setAttribute('data-v', String(\(setup)));</script>
        </body></html>
        """
        let r = await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
        return (r.html, r.diagnostics)
    }

    func testScopeDirectChildOnly() async throws {
        // :scope > .row matches the two direct children, not the nested one.
        let r = await value("box.querySelectorAll(':scope > .row').length")
        XCTAssertTrue(r.diagnostics.isEmpty, "\(r.diagnostics)")
        XCTAssertTrue(r.html.contains("data-v=\"2\""), r.html)
    }

    func testScopeDescendant() async throws {
        // :scope .row matches all three (descendant combinator).
        let r = await value("box.querySelectorAll(':scope .row').length")
        XCTAssertTrue(r.html.contains("data-v=\"3\""), r.html)
    }

    func testPlainChildStillMatchesAll() async throws {
        // A bare `> .row` isn't valid; `.row` (no scope) matches all three.
        let r = await value("box.querySelectorAll('.row').length")
        XCTAssertTrue(r.html.contains("data-v=\"3\""), r.html)
    }

    func testUnknownPseudoUnchanged() async throws {
        // An unsupported pseudo is still consumed/ignored (matches on the rest).
        let r = await value("box.querySelectorAll('p.row:hover').length")
        XCTAssertTrue(r.html.contains("data-v=\"3\""), r.html)
    }
}

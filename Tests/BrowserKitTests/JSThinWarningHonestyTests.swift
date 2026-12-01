// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The thin-page warning must not claim we ran the page's scripts when there were
/// none to run. A script-less static shell (example.com is the live case) was
/// getting "Running the page's scripts did not produce readable content either",
/// which implies scripts existed. The clause now appears only when the tier
/// actually executed at least one script, and names the count.
final class JSThinWarningHonestyTests: XCTestCase {
    func testScriptlessThinPageDoesNotClaimScriptsRan() async throws {
        let html = "<html><head><title>Stub</title></head><body><p>tiny</p></body></html>"
        let url = URL(string: "https://static.example/x")!
        let reader = PageReader(transport: StubTransport(routes: ["/x": (200, html)]))
        let (page, _) = try await reader.page(for: url)
        XCTAssertTrue(page.text.contains("likely rendered with JavaScript"), page.text)
        XCTAssertFalse(page.text.contains("Running"), "must not claim scripts ran on a script-less page:\n\(page.text)")
    }

    func testThinPageWhoseScriptsRanButAddedNothingSaysSo() async throws {
        // The script runs (so scriptsRun > 0) but writes no visible content, so the
        // page stays thin and the honest clause names the one script.
        let html = """
        <html><head><title>Stub</title></head><body><div id="app"></div>
        <script>var total = 1 + 1; window.__cache = total;</script>
        </body></html>
        """
        let url = URL(string: "https://spa.example/y")!
        let reader = PageReader(transport: StubTransport(routes: ["/y": (200, html)]))
        let (page, _) = try await reader.page(for: url)
        XCTAssertTrue(page.text.contains("likely rendered with JavaScript"), page.text)
        XCTAssertTrue(page.text.contains("Running its 1 script did not produce readable content"),
                      "expected the honest ran-scripts clause with a count:\n\(page.text)")
    }
}

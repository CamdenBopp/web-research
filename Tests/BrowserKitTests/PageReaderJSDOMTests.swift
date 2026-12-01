// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Stage 4: the JS-execution tier is wired into the real extraction pipeline.
/// A page that today extracts thin, but whose scripts build the content, now
/// comes back readable with `+jsdom` provenance — while genuinely unrecoverable
/// pages still get the honest "rendered with JavaScript" warning.
final class PageReaderJSDOMTests: XCTestCase {
    private let bodyText = "A substantial paragraph of article body produced entirely by the page's own script at runtime, long enough to clear the thin-content threshold so the extractor treats it as a real document rather than an empty shell."

    func testRescuesHydratedSPA() async throws {
        let shell = """
        <html><head><title>App Shell</title></head><body>
        <div id="root"></div>
        <script>
            const state = { title: "Rendered Headline", body: "\(bodyText)" };
            const root = document.getElementById('root');
            root.innerHTML = '<article><h1>' + state.title + '</h1><p>' + state.body + '</p></article>';
        </script>
        </body></html>
        """
        let transport = StubTransport(routes: ["/app": (200, shell)])
        let reader = PageReader(transport: transport)
        let (page, _) = try await reader.page(for: URL(string: "https://example.com/app")!)

        XCTAssertTrue(page.text.contains("Rendered Headline"), page.text)
        XCTAssertTrue(page.text.contains("produced entirely by the page's own script"), page.text)
        XCTAssertTrue(page.text.contains("jsdom"), "expected +jsdom provenance in front matter:\n\(page.text)")
    }

    func testHonestFailureWhenScriptsCannotRecover() async throws {
        // A shell whose only script is a cross-site bundle we won't (and can't) run.
        let shell = """
        <html><head><title>Empty Shell</title></head><body>
        <div id="root"></div>
        <script src="https://cdn.othersite.com/app.bundle.js"></script>
        </body></html>
        """
        let transport = StubTransport(routes: ["/spa": (200, shell)])
        let reader = PageReader(transport: transport)
        let (page, _) = try await reader.page(for: URL(string: "https://example.com/spa")!)

        XCTAssertTrue(page.text.contains("likely rendered with JavaScript"), page.text)
        XCTAssertFalse(page.text.contains("jsdom"), "no jsdom provenance when nothing was recovered")
    }

    func testDisablingJavaScriptSkipsTheTier() async throws {
        let shell = """
        <html><head><title>App</title></head><body>
        <div id="root"></div>
        <script>document.getElementById('root').innerHTML = '<p>\(bodyText)</p>';</script>
        </body></html>
        """
        let transport = StubTransport(routes: ["/app": (200, shell)])
        let reader = PageReader(transport: transport, executesJavaScript: false)
        let (page, _) = try await reader.page(for: URL(string: "https://example.com/app")!)

        XCTAssertFalse(page.text.contains("jsdom"))
        XCTAssertTrue(page.text.contains("likely rendered with JavaScript"), page.text)
    }
}

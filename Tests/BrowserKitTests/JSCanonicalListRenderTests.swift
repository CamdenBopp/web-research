// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// The most common framework-free render one-liner in the wild:
///   el.innerHTML = items.map(i => `<li>${i.name}</li>`).join('')
/// This pins the full composition — template-literal interpolation, an arrow
/// callback, Array.map, join(''), and an innerHTML set — rendering end to end.
final class JSCanonicalListRenderTests: XCTestCase {
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: URL(string: "https://x.example/")!, transport: nil)
    }

    func testMapTemplateJoinInnerHTML() async throws {
        let html = """
        <html><body><ul id="list"></ul>
        <script>
            const items = [
                { name: 'Refactor parser', count: 3 },
                { name: 'Write tests', count: 12 },
                { name: 'Ship it', count: 1 }
            ];
            document.getElementById('list').innerHTML =
                items.map(i => `<li class="row">${i.name}: ${i.count}</li>`).join('');
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Refactor parser: 3"), result.html)
        XCTAssertTrue(result.html.contains("Write tests: 12"), result.html)
        XCTAssertTrue(result.html.contains("Ship it: 1"), result.html)
        XCTAssertTrue(result.html.contains("class=\"row\""), result.html)
    }

    /// The same shape with a filter in the chain, which is nearly as common.
    func testFilterMapJoin() async throws {
        let html = """
        <html><body><div id="out"></div>
        <script>
            const posts = [
                { title: 'Draft one', published: false },
                { title: 'Live two', published: true },
                { title: 'Live three', published: true }
            ];
            document.getElementById('out').innerHTML = posts
                .filter(p => p.published)
                .map(p => `<article><h2>${p.title}</h2></article>`)
                .join('\\n');
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        // Assert on rendered markup, not the whole document: the <script> source
        // literally contains title: 'Draft one', so a bare contains("Draft one")
        // would match the script text. The rendered heading <h2>Draft one</h2>
        // only ever appears if the unpublished post slipped through the filter.
        XCTAssertTrue(result.html.contains("<h2>Live two</h2>"), result.html)
        XCTAssertTrue(result.html.contains("<h2>Live three</h2>"), result.html)
        XCTAssertFalse(result.html.contains("<h2>Draft one</h2>"), "unpublished item rendered:\n\(result.html)")
    }
}

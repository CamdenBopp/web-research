// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// `Element.replaceChildren()` is a common framework-free render primitive: clear a
/// container, then batch in freshly built nodes (often a <template> clone or a
/// DocumentFragment). Verified end-to-end through the renderer, since the whole
/// point is that a hand-written SPA using it stops coming back thin.
final class JSReplaceChildrenTests: XCTestCase {
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: URL(string: "https://app.example/")!, transport: nil)
    }

    /// The canonical vanilla list render: a <template> row, cloned per item, into a
    /// fragment, then replaceChildren swaps the placeholder out in one shot.
    func testReplaceChildrenWithTemplateClones() async throws {
        let html = """
        <html><body>
        <ul id="list"><li>loading…</li></ul>
        <template id="row"><li class="item"></li></template>
        <script>
            var data = ['Alpha', 'Beta', 'Gamma'];
            var tpl = document.getElementById('row');
            var frag = document.createDocumentFragment();
            data.forEach(function (name) {
                var li = tpl.content.cloneNode(true);
                li.querySelector('.item').textContent = name;
                frag.appendChild(li);
            });
            document.getElementById('list').replaceChildren(frag);
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertFalse(result.html.contains("loading…"), "placeholder should be gone:\n\(result.html)")
        for name in ["Alpha", "Beta", "Gamma"] {
            XCTAssertTrue(result.html.contains(name), "missing \(name):\n\(result.html)")
        }
    }

    /// `replaceChildren()` with no arguments empties the container.
    func testReplaceChildrenNoArgsClears() async throws {
        let html = """
        <html><body>
        <div id="box"><span>old</span><span>content</span></div>
        <script>document.getElementById('box').replaceChildren();</script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("old"), result.html)
        XCTAssertFalse(result.html.contains("content"), result.html)
    }

    /// Strings coerce to text nodes, same as append().
    func testReplaceChildrenMixesNodesAndStrings() async throws {
        let html = """
        <html><body>
        <p id="p">placeholder</p>
        <script>
            var b = document.createElement('strong');
            b.textContent = 'bold';
            document.getElementById('p').replaceChildren('before ', b, ' after');
        </script>
        </body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("placeholder"), result.html)
        XCTAssertTrue(result.html.contains("before "), result.html)
        XCTAssertTrue(result.html.contains("<strong>bold</strong>"), result.html)
        XCTAssertTrue(result.html.contains(" after"), result.html)
    }
}

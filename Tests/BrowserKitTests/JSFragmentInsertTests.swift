// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// prepend/before/after/replaceWith must spread a DocumentFragment into its
/// children, the same way appendChild/append already do. Before this fix they
/// inserted the fragment node itself, leaking a bogus "#fragment" element into the
/// serialized output and dropping the real content.
final class JSFragmentInsertTests: XCTestCase {
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: URL(string: "https://app.example/")!, transport: nil)
    }

    private func buildFragment(_ items: String) -> String {
        """
        var frag = document.createDocumentFragment();
        \(items).forEach(function (t) {
            var el = document.createElement('span');
            el.className = 'chip';
            el.textContent = t;
            frag.appendChild(el);
        });
        """
    }

    func testAfterSpreadsFragmentChildren() async throws {
        let html = """
        <html><body><div id="anchor">anchor</div>
        <script>
            \(buildFragment("['one', 'two']"))
            document.getElementById('anchor').after(frag);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("#fragment"), "fragment node leaked:\n\(result.html)")
        XCTAssertTrue(result.html.contains(">one<"), result.html)
        XCTAssertTrue(result.html.contains(">two<"), result.html)
    }

    func testBeforeSpreadsFragmentChildren() async throws {
        let html = """
        <html><body><div id="anchor">anchor</div>
        <script>
            \(buildFragment("['head-a', 'head-b']"))
            document.getElementById('anchor').before(frag);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("#fragment"), result.html)
        XCTAssertTrue(result.html.contains("head-a") && result.html.contains("head-b"), result.html)
    }

    func testPrependSpreadsFragmentInOrder() async throws {
        let html = """
        <html><body><ul id="list"><li>existing</li></ul>
        <script>
            var frag = document.createDocumentFragment();
            ['first', 'second'].forEach(function (t) {
                var li = document.createElement('li');
                li.textContent = t;
                frag.appendChild(li);
            });
            document.getElementById('list').prepend(frag);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("#fragment"), result.html)
        // order preserved: first, then second, then the pre-existing item
        let firstIdx = result.html.range(of: "first")?.lowerBound
        let secondIdx = result.html.range(of: "second")?.lowerBound
        let existingIdx = result.html.range(of: "existing")?.lowerBound
        XCTAssertNotNil(firstIdx); XCTAssertNotNil(secondIdx); XCTAssertNotNil(existingIdx)
        if let f = firstIdx, let s = secondIdx, let e = existingIdx {
            XCTAssertTrue(f < s && s < e, "expected first < second < existing:\n\(result.html)")
        }
    }

    /// The classic node.insertBefore(fragment, reference) — more common than the
    /// modern sibling methods — must also spread the fragment.
    func testInsertBeforeSpreadsFragment() async throws {
        let html = """
        <html><body><ul id="list"><li id="anchor">anchor</li></ul>
        <script>
            var frag = document.createDocumentFragment();
            ['top-1', 'top-2'].forEach(function (t) {
                var li = document.createElement('li');
                li.textContent = t;
                frag.appendChild(li);
            });
            var list = document.getElementById('list');
            list.insertBefore(frag, document.getElementById('anchor'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("#fragment"), result.html)
        let t1 = result.html.range(of: "top-1")?.lowerBound
        let t2 = result.html.range(of: "top-2")?.lowerBound
        let anchor = result.html.range(of: ">anchor<")?.lowerBound
        XCTAssertNotNil(t1); XCTAssertNotNil(t2); XCTAssertNotNil(anchor)
        if let a = t1, let b = t2, let c = anchor { XCTAssertTrue(a < b && b < c, result.html) }
    }

    /// replaceChild(fragment, old) swaps a placeholder for a fragment's children.
    func testReplaceChildSpreadsFragment() async throws {
        let html = """
        <html><body><div id="host"><span id="ph">placeholder</span></div>
        <script>
            \(buildFragment("['r1', 'r2']"))
            var host = document.getElementById('host');
            host.replaceChild(frag, document.getElementById('ph'));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("placeholder"), result.html)
        XCTAssertFalse(result.html.contains("#fragment"), result.html)
        XCTAssertTrue(result.html.contains(">r1<") && result.html.contains(">r2<"), result.html)
    }

    func testReplaceWithSpreadsFragment() async throws {
        let html = """
        <html><body><div><p id="target">replace me</p></div>
        <script>
            \(buildFragment("['x', 'y']"))
            document.getElementById('target').replaceWith(frag);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertFalse(result.html.contains("replace me"), result.html)
        XCTAssertFalse(result.html.contains("#fragment"), result.html)
        XCTAssertTrue(result.html.contains(">x<") && result.html.contains(">y<"), result.html)
    }
}

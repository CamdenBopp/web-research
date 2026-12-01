// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 5: platform APIs whose absence used to abort a script mid-render —
/// DOMParser, Range, insertAdjacent*/before/after/replaceWith, <template>.content,
/// structuredClone, crypto/performance, TextEncoder, FormData, and the string/array
/// method gaps (matchAll, reduceRight, findLast).
final class JSPlatformAPITests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private func render(_ html: String) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: nil, limits: .default)
    }

    func testDOMParserBuildsAndInjectsContent() async throws {
        let html = """
        <html><body><main id=root></main>
        <script>
            const markup = '<article><h1>Parsed Heading</h1><p>' +
                'This paragraph was built by DOMParser.parseFromString from a string of ' +
                'HTML and then adopted into the live document, which is exactly the vanilla ' +
                'rendering idiom that used to abort when DOMParser was missing.</p></article>';
            const parsed = new DOMParser().parseFromString(markup, 'text/html');
            document.getElementById('root').appendChild(parsed.body.firstChild);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("Parsed Heading"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("built by DOMParser"))
    }

    func testRangeContextualFragmentAndTemplateContent() async throws {
        let html = """
        <html><body>
        <template id=tpl><li class=item>from-template</li></template>
        <ul id=list></ul>
        <script>
            const tpl = document.getElementById('tpl');
            const clone = tpl.content.cloneNode(true);
            document.getElementById('list').appendChild(clone);
            const frag = document.createRange().createContextualFragment('<li class=item>from-range</li>');
            document.getElementById('list').appendChild(frag);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains("from-template"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("from-range"))
    }

    func testAdjacentInsertionMethods() async throws {
        let html = """
        <html><body><div id=host><span id=anchor>x</span></div>
        <script>
            const anchor = document.getElementById('anchor');
            const b = document.createElement('b'); b.textContent = 'before-el';
            anchor.before(b);
            const a = document.createElement('i'); a.textContent = 'after-el';
            anchor.after(a);
            anchor.insertAdjacentHTML('afterend', '<em>adjacent-html</em>');
            const r = document.createElement('u'); r.textContent = 'replaced';
            document.getElementById('host').querySelector('span').replaceWith(r);
            document.body.setAttribute('data-names', document.getElementById('host').getAttributeNames ? 'ok' : 'no');
        </script></body></html>
        """
        let result = await render(html)
        for token in ["before-el", "after-el", "adjacent-html", "replaced"] {
            XCTAssertTrue(result.html.contains(token), "missing \(token)\n\(result.html)\n\(result.diagnostics)")
        }
    }

    func testStringAndArrayMethodGaps() async throws {
        let html = """
        <html><body>
        <script>
            const all = [...'a1b2c3'.matchAll(/([a-z])(\\d)/g)].map(m => m[1] + m[2]).join(',');
            const idx = 'hello world'.search(/world/);
            const sum = [1, 2, 3, 4].reduceRight((acc, n) => acc + '-' + n, 'start');
            const last = [1, 2, 3, 4, 5].findLast(n => n % 2 === 1);
            document.body.setAttribute('data-all', all);
            document.body.setAttribute('data-idx', String(idx));
            document.body.setAttribute('data-sum', sum);
            document.body.setAttribute('data-last', String(last));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-all="a1,b2,c3""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-idx="6""#))
        XCTAssertTrue(result.html.contains(#"data-sum="start-4-3-2-1""#))
        XCTAssertTrue(result.html.contains(#"data-last="5""#))
    }

    func testStructuredCloneIsDeep() async throws {
        let html = """
        <html><body>
        <script>
            const original = { list: [{ n: 1 }], label: 'orig' };
            const copy = structuredClone(original);
            copy.list[0].n = 99;
            copy.label = 'changed';
            document.body.setAttribute('data-orig', String(original.list[0].n) + original.label);
            document.body.setAttribute('data-copy', String(copy.list[0].n) + copy.label);
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.html.contains(#"data-orig="1orig""#), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-copy="99changed""#))
    }

    func testMiscPlatformGlobalsDoNotAbort() async throws {
        let html = """
        <html><body>
        <script>
            const id = crypto.randomUUID();
            const t = performance.now();
            const bytes = new TextEncoder().encode('hi');
            const round = new TextDecoder().decode(bytes);
            const form = new FormData();
            form.append('a', '1'); form.append('a', '2');
            const controller = new AbortController();
            controller.abort();
            let idle = 'pending';
            requestIdleCallback(() => { idle = 'ran'; });
            document.body.setAttribute('data-uuid', String(id.length));
            document.body.setAttribute('data-time', typeof t);
            document.body.setAttribute('data-round', round);
            document.body.setAttribute('data-form', form.getAll('a').join('+'));
            document.body.setAttribute('data-abort', String(controller.signal.aborted));
        </script></body></html>
        """
        let result = await render(html)
        XCTAssertTrue(result.diagnostics.isEmpty, "unexpected diagnostics: \(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-uuid="36""#), result.html)
        XCTAssertTrue(result.html.contains(#"data-time="number""#))
        XCTAssertTrue(result.html.contains(#"data-round="hi""#))
        XCTAssertTrue(result.html.contains(#"data-form="1+2""#))
        XCTAssertTrue(result.html.contains(#"data-abort="true""#))
    }
}

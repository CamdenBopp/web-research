// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Tagged templates `tag`…${x}…`` — the rendering mechanism for lit-html/htm-style
/// libraries and DSLs (css/gql). A tagged template anywhere used to fail the whole
/// script at parse time.
final class JSTaggedTemplateTests: XCTestCase {
    private func render(_ script: String, body: String = "") async -> JSRenderResult {
        await JSRenderer.render(html: "<html><body>\(body)<script>\(script)</script></body></html>",
                                url: URL(string: "https://example.com/")!, transport: nil, limits: .default)
    }

    func testTagReceivesStringsAndValues() async throws {
        let result = await render("""
            function tag(strings, ...values) {
                return strings.reduce((acc, s, i) => acc + s + (i < values.length ? '[' + values[i] + ']' : ''), '');
            }
            const name = 'world', n = 42;
            document.body.setAttribute('data-t', tag`hello ${name}, n=${n}!`);
        """)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains(#"data-t="hello [world], n=[42]!""#), result.html)
    }

    func testHtmlTagRendersContent() async throws {
        // A tiny lit-html-style tag that just concatenates into an HTML string.
        let result = await render("""
            const html = (strings, ...values) =>
                strings.reduce((acc, s, i) => acc + s + (values[i] != null ? values[i] : ''), '');
            const title = 'Tagged Render', body = 'A paragraph long enough to read as genuine article content on the page.';
            document.getElementById('app').innerHTML = html`<article><h1>${title}</h1><p>${body}</p></article>`;
        """, body: "<main id=app></main>")
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("Tagged Render"), result.html)
        XCTAssertTrue(result.html.contains("read as genuine article content"))
    }

    func testMemberTagAndNesting() async throws {
        let result = await render("""
            const dsl = { sql(strings, ...vals) { return strings.join('?') + '|' + vals.join(','); } };
            document.body.setAttribute('data-q', dsl.sql`select * from t where a=${1} and b=${2}`);
        """)
        XCTAssertTrue(result.html.contains(#"data-q="select * from t where a=? and b=?|1,2""#), result.html)
    }
}

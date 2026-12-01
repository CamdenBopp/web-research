// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Round 3: ES modules. `type="module"` scripts run in their own scope and their
/// same-site `import`s are fetched, executed, and bound. Unresolvable (bare or
/// cross-site) imports degrade to undefined with a diagnostic — the module still
/// runs. The dominant modern first-party script format now executes.
final class JSModulesTests: XCTestCase {
    private let base = URL(string: "https://example.com/page")!
    private let body = "A paragraph of article text assembled by an ES module after its imports resolved, comfortably past the substantial-content threshold the extractor uses."

    private func render(_ html: String, routes: [String: (Int, String)]) async -> JSRenderResult {
        await JSRenderer.render(html: html, url: base, transport: StubTransport(routes: routes), limits: .default)
    }

    func testNamedAndDefaultImports() async throws {
        let routes = [
            "/lib/render.js": (200, """
            export function renderInto(el, data) {
                el.innerHTML = '<article><h1>' + data.title + '</h1><p>' + data.body + '</p></article>';
            }
            export const version = '2.1';
            """),
        ]
        let html = """
        <html><body><div id=app></div>
        <script type="module">
            import { renderInto, version } from '/lib/render.js';
            renderInto(document.getElementById('app'), { title: 'Module Rendered', body: '\(body)' });
            document.body.setAttribute('data-version', version);
        </script></body></html>
        """
        let result = await render(html, routes: routes)
        XCTAssertTrue(result.html.contains("Module Rendered"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("data-version=\"2.1\""))
    }

    func testDefaultExport() async throws {
        let routes = ["/lib/greet.js": (200, "export default function (name) { return 'Hi ' + name; }")]
        let html = """
        <html><body>
        <script type="module">
            import greet from '/lib/greet.js';
            document.body.setAttribute('data-g', greet('Ada'));
        </script></body></html>
        """
        let result = await render(html, routes: routes)
        XCTAssertTrue(result.html.contains("data-g=\"Hi Ada\""), "\(result.html)\n\(result.diagnostics)")
    }

    func testNamespaceImport() async throws {
        let routes = ["/lib/util.js": (200, "export const a = 1; export const b = 2;")]
        let html = """
        <html><body>
        <script type="module">
            import * as util from '/lib/util.js';
            document.body.setAttribute('data-sum', String(util.a + util.b));
        </script></body></html>
        """
        let result = await render(html, routes: routes)
        XCTAssertTrue(result.html.contains("data-sum=\"3\""), "\(result.html)\n\(result.diagnostics)")
    }

    func testTransitiveRelativeImport() async throws {
        let routes = [
            "/a.js": (200, "import { greeting } from './b.js'; export function go() { return greeting() + '!'; }"),
            "/b.js": (200, "export function greeting() { return 'from-b'; }"),
        ]
        let html = """
        <html><body>
        <script type="module">
            import { go } from '/a.js';
            document.body.setAttribute('data-x', go());
        </script></body></html>
        """
        let result = await render(html, routes: routes)
        XCTAssertTrue(result.html.contains("data-x=\"from-b!\""), "\(result.html)\n\(result.diagnostics)")
    }

    func testUnresolvedBareImportIsFailSoft() async throws {
        let html = """
        <html><body><div id=app></div>
        <script type="module">
            import React from 'react';
            import { render } from 'react-dom';
            document.getElementById('app').innerHTML = '<article><p>\(body)</p></article>';
        </script></body></html>
        """
        let result = await render(html, routes: [:])
        // The module ran and produced content despite the unrunnable framework imports.
        XCTAssertTrue(result.html.contains("assembled by an ES module"), result.html)
        XCTAssertTrue(result.diagnostics.contains { $0.contains("react") }, "\(result.diagnostics)")
    }

    func testExternalModuleScriptWithImport() async throws {
        let routes = [
            "/main.js": (200, "import { mount } from './widget.js'; mount(document.getElementById('root'));"),
            "/widget.js": (200, "export function mount(el) { el.innerHTML = '<article><h1>Widget</h1><p>\(body)</p></article>'; }"),
        ]
        let html = """
        <html><body><div id=root></div><script type="module" src="/main.js"></script></body></html>
        """
        let result = await render(html, routes: routes)
        XCTAssertTrue(result.html.contains("Widget"), "\(result.html)\n\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("assembled by an ES module"))
    }
}

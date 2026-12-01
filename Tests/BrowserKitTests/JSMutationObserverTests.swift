// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// A working MutationObserver: content added to an observed container after the
/// observer is set up fires the callback, which can render in response. Bounded so
/// a callback that mutates its own target can't loop forever.
final class JSMutationObserverTests: XCTestCase {
    private let url = URL(string: "https://example.com/")!

    func testObserverFiresOnChildListChange() async throws {
        // One script sets up an observer that, when the container gains children,
        // stamps a summary; another script (later, via a timer) adds the children.
        let html = """
        <html><body><div id="container"></div><div id="status"></div>
        <script>
            const container = document.getElementById('container');
            const observer = new MutationObserver((records) => {
                document.getElementById('status').textContent =
                    'observed ' + container.children.length + ' items: ' + records[0].type;
            });
            observer.observe(container, { childList: true });
            setTimeout(() => {
                for (const label of ['Alpha', 'Beta', 'Gamma']) {
                    const item = document.createElement('p');
                    item.textContent = label;
                    container.appendChild(item);
                }
            }, 0);
        </script></body></html>
        """
        let result = await JSRenderer.render(html: html, url: url, transport: nil, limits: .default)
        XCTAssertTrue(result.diagnostics.isEmpty, "\(result.diagnostics)")
        XCTAssertTrue(result.html.contains("observed 3 items: childList"), result.html)
        XCTAssertTrue(result.html.contains("Alpha") && result.html.contains("Gamma"))
    }

    func testObserverThatMutatesItsTargetIsBounded() async throws {
        // A pathological observer that appends on every change must not hang; the
        // fire budget stops it and the render still completes.
        let html = """
        <html><body><div id="box"></div>
        <script>
            const box = document.getElementById('box');
            const observer = new MutationObserver(() => {
                const p = document.createElement('p');
                p.textContent = 'more';
                box.appendChild(p);
            });
            observer.observe(box, { childList: true });
            box.appendChild(document.createElement('span'));
        </script></body></html>
        """
        let start = Date()
        let result = await JSRenderer.render(html: html, url: url, transport: nil, limits: .default)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5.0, "observer loop must be bounded")
        // It fired a bounded number of times, then stopped — no crash, no hang.
        XCTAssertTrue(result.html.contains("more"), result.html)
    }
}

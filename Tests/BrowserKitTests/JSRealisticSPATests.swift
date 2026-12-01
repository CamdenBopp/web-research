// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Composite integration: a realistic first-party SPA that leans on many features
/// at once — embedded JSON hydration, an ES class, filter/map/template literals,
/// classList, and a DOMContentLoaded handler — must render substantial, extractable
/// content through the real PageReader path (adopted over the thin "Loading…" shell).
/// This pins that the tier's pieces compose into a whole page, not just in isolation.
final class JSRealisticSPATests: XCTestCase {
    func testDashboardRendersEndToEnd() async throws {
        let html = """
        <html><head><title>Team Dashboard</title></head><body>
          <main id="app"><p>Loading…</p></main>
          <script id="data" type="application/json">
            {"team":"Blue Falcons","members":[
              {"name":"Ada Lovelace","score":92,"active":true,"bio":"Leads the analytical engine working group and mentors three junior engineers this quarter."},
              {"name":"Grace Hopper","score":88,"active":true,"bio":"Owns the compiler toolchain and shipped the new debugger integration last sprint."},
              {"name":"Alan Turing","score":95,"active":true,"bio":"Drives the machine intelligence research track and the pattern-matching subsystem."},
              {"name":"Retired Member","score":0,"active":false,"bio":"No longer on the active roster and should not appear in the rendered dashboard."}
            ]}
          </script>
          <script>
            class Dashboard {
              constructor(data) { this.data = data; }
              activeMembers() { return this.data.members.filter(m => m.active); }
              render(root) {
                const cards = this.activeMembers()
                  .map(m => `<li class="member"><strong>${m.name}</strong> (${m.score}): ${m.bio}</li>`)
                  .join('');
                root.innerHTML = `<h1>Team ${this.data.team}</h1><ul>${cards}</ul>`;
                root.classList.add('ready');
              }
            }
            const raw = JSON.parse(document.getElementById('data').textContent);
            const board = new Dashboard(raw);
            document.addEventListener('DOMContentLoaded', () => board.render(document.getElementById('app')));
          </script>
        </body></html>
        """
        let url = URL(string: "https://dash.example/team?view=active")!
        let reader = PageReader(transport: StubTransport(routes: ["/team": (200, html)]))
        let (page, _) = try await reader.page(for: url)

        XCTAssertFalse(page.text.contains("Loading…"), page.text.prefix(500).description)
        // (The extractor uses the document <title> as the heading and drops the
        // in-body <h1>, so assert on the rendered list content, not the h1 text.)
        XCTAssertTrue(page.text.contains("Ada Lovelace"), page.text.prefix(800).description)
        XCTAssertTrue(page.text.contains("Grace Hopper"), page.text.prefix(800).description)
        XCTAssertTrue(page.text.contains("Alan Turing"), page.text.prefix(800).description)
        XCTAssertTrue(page.text.contains("analytical engine"), page.text.prefix(800).description)
        // The inactive member is filtered out.
        XCTAssertFalse(page.text.contains("Retired Member"), page.text.prefix(800).description)
        // The JS-free tier was adopted.
        XCTAssertTrue(page.text.contains("+jsdom"), page.text.prefix(500).description)
    }
}

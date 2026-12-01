// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

/// Offline, deterministic end-to-end runs of the full pipeline over recorded
/// cassettes (spec §5.7). No network: a missing cassette entry is a test
/// failure, not a live fetch. Re-record with:
///   swift run bkfetch --record Tests/BrowserKitTests/Cassettes <urls>
final class CassetteReplayTests: XCTestCase {
    private func replaySession() throws -> PageSession {
        let dir = try XCTUnwrap(Bundle.module.url(forResource: "Cassettes", withExtension: nil))
        return PageSession(cassetteDirectory: dir, mode: .replay)
    }

    func testArticleViaSiteRules() async throws {
        let session = try replaySession()
        let url = try XCTUnwrap(URL(string: "https://www.theguardian.com/world/2026/aug/03/stronger-eu-borders-physical-barriers-ceuta-von-der-leyen"))
        let result = try await session.fetch(url)

        XCTAssertTrue(result.text.contains("extractor: \"fivefilters\""))
        XCTAssertTrue(result.text.contains("title: \"Stronger EU borders needed after Ceuta crisis, von der Leyen says\""))
        XCTAssertTrue(result.text.contains("author: \"Jennifer Rankin\""))
        XCTAssertTrue(result.text.contains("president of the European Commission"))
        XCTAssertGreaterThan(result.text.count, 4000)
    }

    func testRedirectStubChain() async throws {
        let session = try replaySession()
        let url = try XCTUnwrap(URL(string: "https://blog.rust-lang.org/2016/05/16/rust-at-one-year.html"))
        let result = try await session.fetch(url)

        XCTAssertTrue(result.text.contains("title: \"One year of Rust\""))
        XCTAssertTrue(result.text.contains("Followed the page's redirect stub"))
        XCTAssertGreaterThan(result.text.count, 5000)
    }

    func testFeedRendering() async throws {
        let session = try replaySession()
        let url = try XCTUnwrap(URL(string: "https://daringfireball.net/feeds/main"))
        let result = try await session.fetch(url)

        XCTAssertTrue(result.text.contains("kind: \"feed\""))
        XCTAssertTrue(result.text.contains("title: \"Daring Fireball\""))
        XCTAssertTrue(result.text.contains("- ["))
    }

    func testMissingCassetteIsAnError() async throws {
        let session = try replaySession()
        let url = try XCTUnwrap(URL(string: "https://never-recorded.example.com/page"))
        do {
            _ = try await session.fetch(url)
            XCTFail("expected a missing-cassette error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("cassette") ||
                          error.localizedDescription.contains("cassette"))
        }
    }

    /// Byte-identical output across two replays — the determinism claim.
    func testReplayIsDeterministic() async throws {
        let url = try XCTUnwrap(URL(string: "https://www.theguardian.com/world/2026/aug/03/stronger-eu-borders-physical-barriers-ceuta-von-der-leyen"))
        // Separate sessions so the page cache can't fake it.
        let first = try await replaySession().fetch(url)
        let second = try await replaySession().fetch(url)
        XCTAssertEqual(first.text, second.text)
    }
}

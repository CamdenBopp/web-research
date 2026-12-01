// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class UTF8SearchTests: XCTestCase {
    func testFindsByteLiteralSubstrings() {
        XCTAssertTrue(UTF8Search.contains("__NUXT__", in: "<script>window.__NUXT__={}</script>"))
        XCTAssertTrue(UTF8Search.contains("東京", in: "Grüße aus 東京"))
        XCTAssertTrue(UTF8Search.contains("", in: "anything"))
        XCTAssertFalse(UTF8Search.contains("__NUXT__", in: "window.__NUXT_={}"))
        XCTAssertFalse(UTF8Search.contains("longer than haystack", in: "short"))
        XCTAssertFalse(UTF8Search.contains("x", in: ""))
    }

    func testIsCaseSensitive() {
        XCTAssertFalse(UTF8Search.contains("__nuxt__", in: "window.__NUXT__={}"))
    }

    /// The state probe now matches bytes where Foundation matched Characters.
    /// The one place they differ, a combining mark fused onto the name's last
    /// "_", must still recover nothing, as before.
    func testStateProbeIgnoresNameFusedWithCombiningMark() {
        let body = String(repeating: "Body text for the article. ", count: 30)
        let fused = "<script>window.__NUXT__\u{301} = {\"articleBody\": \"\(body)\"};</script>"
        XCTAssertFalse(fused.contains("__NUXT__"), "Foundation does not see the name")
        let url = URL(string: "https://example.com/")!
        XCTAssertNil(PayloadRecovery.recover(html: "<html><body>\(fused)</body></html>", url: url))

        let clean = "<script>window.__NUXT__ = {\"articleBody\": \"\(body)\"};</script>"
        XCTAssertEqual(PayloadRecovery.recover(html: "<html><body>\(clean)</body></html>", url: url)?.source, "payload/state")
    }
}

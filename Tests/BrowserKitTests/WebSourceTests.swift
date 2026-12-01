// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class WebSourceTests: XCTestCase {
    func testDomainStripsWWW() {
        let source = WebSource(number: 1, title: "Example", urlString: "https://www.example.com/path")
        XCTAssertEqual(source.domain, "example.com")
    }

    func testEncodeDecodeRoundTrip() {
        let sources = [
            WebSource(number: 1, title: "A", urlString: "https://a.com"),
            WebSource(number: 2, title: "B", urlString: "https://b.com"),
        ]
        let json = WebSource.encodeList(sources)
        XCTAssertNotNil(json)
        XCTAssertEqual(WebSource.decodeList(json), sources)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import FullTextRSS

/// Expected values are what PHP's str_replace returns for the same arguments.
final class PHPStringTests: XCTestCase {
    private func replace(_ search: String, _ with: String, _ subject: String) -> (String, Int) {
        let r = PHPString.strReplace(search, with, subject)
        return (r.result, r.count)
    }

    func testReplacesEveryOccurrence() {
        XCTAssertTrue(replace("<br>", "<p>", "a<br>b<br>c") == ("a<p>b<p>c", 2))
    }

    func testNoMatchReturnsSubjectUnchanged() {
        XCTAssertTrue(replace("zz", "y", "abc") == ("abc", 0))
    }

    func testEmptySearchReplacesNothing() {
        XCTAssertTrue(replace("", "y", "abc") == ("abc", 0))
    }

    func testMatchesAreNonOverlappingLeftToRight() {
        // str_replace("aa", "b", "aaaaa") === "bba"
        XCTAssertTrue(replace("aa", "b", "aaaaa") == ("bba", 2))
    }

    func testReplacementIsNotRescanned() {
        // str_replace("a", "aa", "aba") === "aabaa"
        XCTAssertTrue(replace("a", "aa", "aba") == ("aabaa", 2))
    }

    func testDeletesAndHandlesMatchesAtBothEnds() {
        XCTAssertTrue(replace("<!--x-->", "", "<!--x-->mid<!--x-->") == ("mid", 2))
    }

    func testMultibyteTextStaysValid() {
        XCTAssertTrue(replace("<em>", "", "Grüße <em>von</em> 東京") == ("Grüße von</em> 東京", 1))
    }

    func testMatchesBytesNotCanonicalEquivalents() {
        // PHP compares bytes: KELVIN SIGN (U+212A) is not "K", and a
        // decomposed é is not the precomposed one. Foundation matches both.
        XCTAssertTrue(replace("K", "k", "\u{212A}") == ("\u{212A}", 0))
        XCTAssertTrue(replace("\u{E9}", "e", "e\u{301}") == ("e\u{301}", 0))
    }
}

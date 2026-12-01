// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import HTMLDOM
@testable import Readability

/// MarkupRewrite replaces two preg_replace calls. The oracle is the regex it
/// replaced, run through Preg on the same input.
final class MarkupRewriteTests: XCTestCase {
    private let brPattern = Readability.RE.replaceBrs
    private let fontPattern = Readability.RE.replaceFonts

    /// Deterministic generator (SplitMix64) so a failure reproduces.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private let tokens = [
        "<br>", "<br/>", "<BR>", "<bR class=x>", "<br", "<b", "<", ">", "r>",
        " ", "\n", "\r\n", "\t", "\u{0B}", "&nbsp;",
        "<font>", "</font>", "<FONT color=red>", "</FoNt >", "<font", "</", "/", "fo", "nt", "<fon",
        "<p>", "</p>", "x", "é", "東", "ſ", "\u{212A}", "e\u{301}", "🙂",
    ]

    private func randomHTML(_ rng: inout SeededGenerator) -> String {
        let count = Int.random(in: 0...24, using: &rng)
        return (0..<count).map { _ in tokens.randomElement(using: &rng) ?? "" }.joined()
    }

    func testMatchesRegexOnFuzzedMarkup() {
        var rng = SeededGenerator(state: 0xB0_0B5)
        for _ in 0..<20_000 {
            let html = randomHTML(&rng)
            XCTAssertEqual(MarkupRewrite.replaceBrRuns(html),
                           Preg.replace(brPattern, "</p><p>", html, [.caseInsensitive]),
                           "br: \(html.debugDescription)")
            XCTAssertEqual(MarkupRewrite.replaceFontTags(html),
                           Preg.replace(fontPattern, "<$1span>", html, [.caseInsensitive]),
                           "font: \(html.debugDescription)")
        }
    }

    func testKnownCases() {
        XCTAssertEqual(MarkupRewrite.replaceBrRuns("a<br><br>b"), "a</p><p>b")
        XCTAssertEqual(MarkupRewrite.replaceBrRuns("a<br>\n <BR/>\r\n<br class=x> b"), "a</p><p>b")
        XCTAssertEqual(MarkupRewrite.replaceBrRuns("a<br>b<br>c"), "a<br>b<br>c")
        XCTAssertEqual(MarkupRewrite.replaceFontTags("<FONT face=x>hi</font >"), "<span>hi</span>")
        XCTAssertEqual(MarkupRewrite.replaceFontTags("font-family: x; <fonts>"), "font-family: x; <span>")
    }

    /// Many "<br" openings share one far ">". Each opening's lookup must reuse
    /// the cached ">" rather than rescan, or this is quadratic.
    func testUnclosedTagsStayLinear() {
        func seconds(_ n: Int) -> Double {
            let html = String(repeating: "<br a", count: n) + ">"
            let clock = ContinuousClock()
            let elapsed = (0..<3).map { _ in clock.measure { _ = MarkupRewrite.replaceBrRuns(html) } }.min() ?? .zero
            return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        }
        _ = seconds(1_000)
        let base = seconds(20_000)
        let doubled = seconds(40_000)
        XCTAssertLessThan(doubled / base, 3, "20k: \(base)s, 40k: \(doubled)s")
    }
}

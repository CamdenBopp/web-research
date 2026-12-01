// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
import SwiftSoup
@testable import BrowserKit

/// `DefuddleScoreIndex` replaces per-element `text()` + `select()` walks in
/// `findContentRoot`. It must agree with them exactly, and it must stay linear
/// in nesting depth, which the walks did not.
final class DefuddleScoreIndexTests: XCTestCase {
    /// The stats `scoreElement` measured before the index, straight from SwiftSoup.
    private func measured(_ element: Element) throws -> DefuddleScoreIndex.Stats {
        let text = try element.text()
        return DefuddleScoreIndex.Stats(
            words: text.split { $0.isWhitespace || $0.isNewline }.count,
            commas: text.filter { $0 == "," }.count,
            paragraphs: try element.select("p").count,
            links: try element.select("a").count,
            images: try element.select("img").count,
            hasRichContent: try element.select("pre, code, blockquote, figure, img, table").count > 0,
            hasChrome: try element.select("nav, aside, footer").count > 0
        )
    }

    private func assertMatchesSwiftSoup(_ html: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let document = try SwiftSoup.parse(html)
        let index = DefuddleScoreIndex(root: document)
        for element in try document.getAllElements().array() {
            let stats = try XCTUnwrap(index.stats(for: element), "<\(element.tagName())> not indexed", file: file, line: line)
            let markup = try element.outerHtml()
            XCTAssertEqual(stats, try measured(element), "<\(element.tagName())> \(markup)", file: file, line: line)
        }
    }

    func testMatchesSwiftSoupOnEveryElement() throws {
        // Words spanning inline boundaries, blocks and <br> as separators, a
        // block with trailing inline text ("x</div>b" does not split), script
        // and style data, comments, nested counted tags, pre whitespace.
        try assertMatchesSwiftSoup("""
        <html><head><title>T</title><style>p { a: b, c }</style></head><body>
        <main class="post-content"><article>
          <h1>Head<b>line</b> here</h1>
          <p>Get <em>this</em> latest, delivered <a href="/x">twice</a>, weekly.</p>
          <div>a<div>x</div>b<br>c<span>d</span> e</div>
          <section><p>one, two<p>three</section>
          <pre>  keep
             spacing ,  </pre>
          <figure><img src="a.png"><figcaption>cap</figcaption></figure>
          <!-- a, comment -->
          <script>var a = [1, 2, 3];</script>
          <aside><nav><a>n1</a><a>n2</a></nav></aside>
          <table><tr><td>c1</td><td>c2,c3</td></tr></table>
        </article></main>
        <footer>foot</footer>
        </body></html>
        """)
    }

    func testCountsWordsAcrossNonASCIIInlineBoundaries() throws {
        // SwiftSoup 2.13.6-2.13.9 text() drops the space after an inline
        // element whose text is non-ASCII with no whitespace ("Commonweal’s"),
        // returning "Commonweal’slatest". The index counts the words the
        // markup actually has.
        let document = try SwiftSoup.parse("<p>Get <em>Commonweal’s</em> latest, delivered.</p>")
        let paragraph = try XCTUnwrap(document.select("p").first())
        XCTAssertEqual(DefuddleScoreIndex(root: document).stats(for: paragraph)?.words, 4)
    }

    func testElementOutsideIndexedTreeHasNoStats() throws {
        let document = try SwiftSoup.parse("<p>in</p>")
        let other = try SwiftSoup.parse("<p>out</p>")
        XCTAssertNil(DefuddleScoreIndex(root: document).stats(for: try XCTUnwrap(other.select("p").first())))
    }

    /// Every nested block is a scoring candidate. Measuring each one walked its
    /// whole subtree, so doubling the depth roughly quadrupled the time.
    func testContentRootSearchIsLinearInNestingDepth() throws {
        func page(depth: Int) -> String {
            String(repeating: "<div>short text here ", count: depth)
                + String(repeating: "</div>", count: depth)
        }
        // findContentRoot alone: pruning the chosen root has its own cost
        // (SwiftSoup's Node.remove() is O(depth)) that would mask this one.
        let defuddle = Defuddle(url: try XCTUnwrap(URL(string: "https://example.com/")))
        func seconds(depth: Int) throws -> Double {
            let document = try SwiftSoup.parse("<html><body>\(page(depth: depth))</body></html>")
            let clock = ContinuousClock()
            // Best of three, so a scheduling hiccup can't fake a slope.
            let elapsed = try (0..<3).map { _ in
                try clock.measure { _ = try defuddle.findContentRoot(document: document) }
            }.min() ?? .zero
            return Double(elapsed.components.attoseconds) / 1e18 + Double(elapsed.components.seconds)
        }
        _ = try seconds(depth: 100) // warm up
        let base = try seconds(depth: 1_000)
        let doubled = try seconds(depth: 2_000)
        // Linear doubles (2x); quadratic quadruples (4x).
        XCTAssertLessThan(doubled / base, 3, "depth 1000: \(base)s, depth 2000: \(doubled)s")
    }
}

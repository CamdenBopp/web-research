// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// Derived from Defuddle; upstream MIT notice: LICENSES/Defuddle-MIT.txt
import Foundation
import SwiftSoup

/// The inputs to Defuddle's content score for every element of a document,
/// computed in one pre-order pass.
///
/// `findContentRoot` scores every `article, main, section, div, td` under each
/// entry point. Scoring one element used to call `text()` and five `select()`s,
/// each a full walk of its subtree, so nested blocks made the pass quadratic in
/// page depth: it was ~40% of `Defuddle.parse` on the 120-page corpus.
///
/// `Element.text()` is a pre-order walk too: text nodes contribute their text
/// and block/`<br>` elements contribute a separator. So an element's text is a
/// contiguous span of one document-wide stream (modulo whitespace, which word
/// splitting ignores). Word and comma counts over a span come from prefix sums,
/// and `select(tag).count` (self included) from pre-order tag counters.
///
/// The index describes the tree as it was built. Callers that mutate the tree
/// while scoring must not use it.
struct DefuddleScoreIndex {
    struct Stats: Equatable {
        var words: Int
        var commas: Int
        var paragraphs: Int
        var links: Int
        var images: Int
        /// Self or a descendant is `pre, code, blockquote, figure, img, table`.
        var hasRichContent: Bool
        /// Self or a descendant is `nav, aside, footer`.
        var hasChrome: Bool
    }

    private enum Counter: Int, CaseIterable {
        case paragraph, link, image, rich, chrome
    }

    private static let richTags: Set<String> = ["pre", "code", "blockquote", "figure", "img", "table"]
    private static let chromeTags: Set<String> = ["nav", "aside", "footer"]

    private struct Span {
        var textStart: Int
        var textEnd: Int
        var countersAtEntry: [Int]
        var countersAtExit: [Int]
    }

    /// Per stream character: is it whitespace (the same test `countWords` uses).
    private var isWhitespace: [Bool] = []
    /// `wordStarts[i]` = word starts among stream characters `0..<i`.
    private var wordStarts: [Int] = [0]
    /// `commaPrefix[i]` = commas among stream characters `0..<i`.
    private var commaPrefix: [Int] = [0]
    private var spans: [ObjectIdentifier: Span] = [:]

    init(root: Element) {
        var counters = [Int](repeating: 0, count: Counter.allCases.count)
        // Explicit stack: real pages nest deeper than the call stack tolerates.
        enum Step { case enter(Node), exit(Element) }
        var stack: [Step] = [.enter(root)]

        while let step = stack.popLast() {
            switch step {
            case .exit(let element):
                spans[ObjectIdentifier(element)]?.textEnd = isWhitespace.count
                spans[ObjectIdentifier(element)]?.countersAtExit = counters
            case .enter(let node):
                if let text = node as? TextNode {
                    for character in text.getWholeText() { append(character) }
                    continue
                }
                guard let element = node as? Element else { continue }
                let entryCounters = counters
                let tag = element.tagNameNormal()
                if tag == "p" { counters[Counter.paragraph.rawValue] += 1 }
                if tag == "a" { counters[Counter.link.rawValue] += 1 }
                if tag == "img" { counters[Counter.image.rawValue] += 1 }
                if Self.richTags.contains(tag) { counters[Counter.rich.rawValue] += 1 }
                if Self.chromeTags.contains(tag) { counters[Counter.chrome.rawValue] += 1 }
                // text() separates blocks and <br> with whitespace; without it
                // "a<div>b</div>" would count as one word.
                if element.isBlock() || tag == "br" { append(" ") }
                spans[ObjectIdentifier(element)] = Span(
                    textStart: isWhitespace.count, textEnd: isWhitespace.count,
                    countersAtEntry: entryCounters, countersAtExit: entryCounters
                )
                stack.append(.exit(element))
                for child in element.getChildNodes().reversed() {
                    stack.append(.enter(child))
                }
            }
        }
    }

    private mutating func append(_ character: Character) {
        let white = character.isWhitespace || character.isNewline
        let startsWord = !white && (isWhitespace.last ?? true)
        isWhitespace.append(white)
        wordStarts.append(wordStarts[wordStarts.count - 1] + (startsWord ? 1 : 0))
        commaPrefix.append(commaPrefix[commaPrefix.count - 1] + (character == "," ? 1 : 0))
    }

    /// Stats for an element inside the indexed root, or nil for one that was
    /// not there when the index was built.
    func stats(for element: Element) -> Stats? {
        guard let span = spans[ObjectIdentifier(element)] else { return nil }
        let start = span.textStart, end = span.textEnd
        var words = wordStarts[end] - wordStarts[start]
        // A word already running into the span starts a word of its own text
        // ("x<b>foo</b>": the span "foo" is one word, not a continuation).
        if start < end, start > 0, !isWhitespace[start], !isWhitespace[start - 1] {
            words += 1
        }
        func count(_ counter: Counter) -> Int {
            span.countersAtExit[counter.rawValue] - span.countersAtEntry[counter.rawValue]
        }
        return Stats(
            words: words,
            commas: commaPrefix[end] - commaPrefix[start],
            paragraphs: count(.paragraph),
            links: count(.link),
            images: count(.image),
            hasRichContent: count(.rich) > 0,
            hasChrome: count(.chrome) > 0
        )
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Byte scanners for the two whole-page rewrites Readability runs before
/// parsing. Each one is equal to its `preg_replace` pattern.
///
/// Through NSRegularExpression, each rewrite bridged the page to UTF-16 and
/// ran ICU over all of it. On the 120-page corpus the pair cost ~10% of the
/// extraction pipeline, mostly to replace `<font>` tags that almost no page
/// has. Neither pattern backtracks in a way that matters: `[^>]*` always runs
/// to the first `>`, so a scanner can follow the regex exactly.
enum MarkupRewrite {
    private static let lt = UInt8(ascii: "<")
    private static let gt = UInt8(ascii: ">")
    private static let slash = UInt8(ascii: "/")
    private static let asciiCaseBit: UInt8 = 0x20
    /// `[ \n\r\t]` in the br pattern.
    private static let brRunWhitespace: Set<UInt8> = [0x20, 0x0A, 0x0D, 0x09]
    private static let paragraphBreak = Array("</p><p>".utf8)

    /// `preg_replace('/(<br[^>]*>[ \n\r\t]*){2,}/i', '</p><p>', $html)`
    static func replaceBrRuns(_ html: String) -> String {
        rewrite(html) { bytes, start, nextGT in
            var end = start
            var units = 0
            // One unit: "<br" (any case), anything up to the first ">", then
            // the whitespace class. Greedy, so keep taking units.
            while hasPrefix(bytes, at: end, lowercased: "<br"),
                  let close = nextGT(end + 3) {
                units += 1
                end = close + 1
                while end < bytes.count, brRunWhitespace.contains(bytes[end]) { end += 1 }
            }
            return units >= 2 ? (end, paragraphBreak) : nil
        }
    }

    /// `preg_replace('/<(\/?)font[^>]*>/i', '<$1span>', $html)`
    static func replaceFontTags(_ html: String) -> String {
        rewrite(html) { bytes, start, nextGT in
            let closing = start + 1 < bytes.count && bytes[start + 1] == slash
            let name = start + (closing ? 2 : 1)
            guard hasPrefix(bytes, at: name, lowercased: "font"), let close = nextGT(name + 4) else { return nil }
            return (close + 1, Array((closing ? "</span>" : "<span>").utf8))
        }
    }

    /// Scans left to right. At each offset `match` either declines or returns
    /// where the match ends and what replaces it; scanning resumes at the end,
    /// as preg_replace does. `nextGT(from)` is the first ">" at or after
    /// `from`. It is cached, so a page of unclosed tags stays linear.
    private static func rewrite(
        _ html: String,
        match: (_ bytes: [UInt8], _ start: Int, _ nextGT: (Int) -> Int?) -> (end: Int, replacement: [UInt8])?
    ) -> String {
        let bytes = Array(html.utf8)
        // The last search: from `searchedFrom`, the first ">" was `found`, so
        // any `from` in searchedFrom...found has the same answer.
        var cache: (searchedFrom: Int, found: Int)? = nil
        var noGTFrom = Int.max // no ">" at or after this offset
        func nextGT(_ from: Int) -> Int? {
            if from >= noGTFrom { return nil }
            if let cache, cache.searchedFrom <= from, from <= cache.found { return cache.found }
            guard let found = bytes[min(from, bytes.count)...].firstIndex(of: gt) else {
                noGTFrom = from
                return nil
            }
            cache = (from, found)
            return found
        }

        var output: [UInt8] = []
        var copied = 0
        var replacedAny = false
        var index = 0
        while index < bytes.count {
            guard bytes[index] == lt, let hit = match(bytes, index, nextGT) else {
                index += 1
                continue
            }
            output.append(contentsOf: bytes[copied..<index])
            output.append(contentsOf: hit.replacement)
            copied = hit.end
            index = hit.end
            replacedAny = true
        }
        guard replacedAny else { return html }
        output.append(contentsOf: bytes[copied...])
        // Matches start and end on ASCII bytes, so the splice stays valid UTF-8.
        return String(decoding: output, as: UTF8.self)
    }

    private static func hasPrefix(_ bytes: [UInt8], at offset: Int, lowercased prefix: String) -> Bool {
        let pattern = prefix.utf8
        guard offset + pattern.count <= bytes.count else { return false }
        for (i, expected) in pattern.enumerated() {
            let byte = bytes[offset + i]
            let isLetter = (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(expected)
            if byte != expected && !(isLetter && byte | asciiCaseBit == expected) { return false }
        }
        return true
    }
}

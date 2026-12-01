// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// PHP string functions whose semantics the port depends on.
enum PHPString {
    /// PHP `str_replace` for one search string: byte-literal, left to right,
    /// non-overlapping, and the replacement is never rescanned. An empty search
    /// replaces nothing.
    ///
    /// Foundation's `replacingOccurrences(of:with:)` is not a substitute. It
    /// matches by canonical equivalence (KELVIN SIGN matches "K"), which PHP
    /// does not, and it walks the page Character by Character. Counting
    /// find_string hits with `components(separatedBy:)` that way was ~19% of
    /// the whole extraction pipeline on the 120-page corpus.
    static func strReplace(_ search: String, _ replace: String, _ subject: String) -> (result: String, count: Int) {
        guard !search.isEmpty else { return (subject, 0) }
        let offsets = withBytes(subject) { hay in withBytes(search) { needle in matchOffsets(of: needle, in: hay) } }
        guard !offsets.isEmpty else { return (subject, 0) }

        let searchLength = search.utf8.count
        var result: [UInt8] = []
        result.reserveCapacity(subject.utf8.count + offsets.count * (replace.utf8.count - searchLength))
        withBytes(subject) { hay in
            var copied = 0
            for offset in offsets {
                result.append(contentsOf: hay[copied..<offset])
                result.append(contentsOf: replace.utf8)
                copied = offset + searchLength
            }
            result.append(contentsOf: hay[copied...])
        }
        // A valid UTF-8 needle only matches on scalar boundaries, so the
        // spliced bytes stay valid UTF-8.
        return (String(decoding: result, as: UTF8.self), offsets.count)
    }

    private static func withBytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) { return result }
        return Array(string.utf8).withUnsafeBufferPointer(body)
    }

    /// Start offsets of non-overlapping matches, left to right.
    private static func matchOffsets(of needle: UnsafeBufferPointer<UInt8>, in hay: UnsafeBufferPointer<UInt8>) -> [Int] {
        guard let hayBase = hay.baseAddress, let needleBase = needle.baseAddress, !needle.isEmpty else { return [] }
        var offsets: [Int] = []
        var start = 0
        while hay.count - start >= needle.count,
              let hit = memmem(hayBase + start, hay.count - start, needleBase, needle.count) {
            let offset = UnsafeRawPointer(hayBase).distance(to: UnsafeRawPointer(hit))
            offsets.append(offset)
            start = offset + needle.count
        }
        return offsets
    }
}

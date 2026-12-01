// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import SwiftSoup

/// `<script>` lookups by `type` or `id` without an attribute selector.
///
/// SwiftSoup answers `script[type=…]` by building a query index of that
/// attribute over every element in the document. On the 120-page corpus that
/// index cost more than parsing the page. A page has a handful of scripts, so
/// filtering the tag list gives the same elements for a fraction of the work.
enum ScriptElements {
    /// Scripts that `script[type=<type>]` selects: `type` present and
    /// non-empty, ASCII whitespace trimmed, ASCII case-insensitive. Document order.
    static func withType(_ type: String, in document: Document) -> [Element] {
        let wanted = Array(type.utf8).map(asciiLowercased)
        return all(in: document).filter { script in
            guard let value = try? script.attr("type"), !value.isEmpty else { return false }
            return trimmingASCIIWhitespace(Array(value.utf8)).map(asciiLowercased) == wanted
        }
    }

    /// The first script that `script#<id>` selects (exact, case-sensitive id).
    static func withID(_ id: String, in document: Document) -> Element? {
        all(in: document).first { $0.id() == id }
    }

    private static func all(in document: Document) -> [Element] {
        (try? document.getElementsByTag("script").array()) ?? []
    }

    // Bytes, not Characters: "\r\n" is one Character but two whitespace bytes.
    private static let asciiWhitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D, 0x0C] // space \t \n \r \f
    private static let asciiUppercase = UInt8(ascii: "A")...UInt8(ascii: "Z")
    private static let asciiCaseOffset = UInt8(ascii: "a") - UInt8(ascii: "A")

    private static func trimmingASCIIWhitespace(_ bytes: [UInt8]) -> ArraySlice<UInt8> {
        guard let first = bytes.firstIndex(where: { !asciiWhitespace.contains($0) }),
              let last = bytes.lastIndex(where: { !asciiWhitespace.contains($0) })
        else { return [] }
        return bytes[first...last]
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        asciiUppercase.contains(byte) ? byte + asciiCaseOffset : byte
    }
}

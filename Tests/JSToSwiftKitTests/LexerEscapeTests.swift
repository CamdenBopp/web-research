// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import Testing
@testable import JSToSwiftKit

/// The lexer must cook the full JS string-escape set. Regression guard for a bug
/// where the escape switch's `default` arm dropped the backslash and kept the rest
/// verbatim, so `'́'` lexed as the five characters `u0301` (plus the `e`),
/// making `'é'` five characters instead of one. `\uXXXX`/`\u{…}`/`\xHH` are
/// everywhere in minified bundles and embedded JSON, so this quietly corrupted text.
@Suite("String escape decoding")
struct LexerEscapeTests {
    private func cooked(_ source: String) throws -> String {
        guard case let .string(value) = try Parser.parseExpressionSource(source) else {
            Issue.record("expected a string literal for \(source)"); return "?"
        }
        return value
    }

    @Test("\\uXXXX decodes to one BMP scalar")
    func unicodeFourDigit() throws {
        #expect(try cooked("'\\u00e9'") == "é")
        #expect(try cooked("'\\u0041\\u0042'") == "AB")
        #expect(try cooked("'\\u00e9'").count == 1)
    }

    @Test("\\u{…} decodes an astral scalar")
    func unicodeBrace() throws {
        #expect(try cooked("'\\u{1F600}'").unicodeScalars.first?.value == 0x1F600)
    }

    @Test("a \\uD83D\\uDE00 surrogate pair combines into one scalar")
    func surrogatePair() throws {
        #expect(try cooked("'\\uD83D\\uDE00'").unicodeScalars.first?.value == 0x1F600)
    }

    @Test("\\xHH decodes a Latin-1 byte")
    func hexEscape() throws {
        #expect(try cooked("'\\x41\\x42'") == "AB")
    }

    @Test("\\b \\f \\v decode to their control codes, not letters")
    func controlEscapes() throws {
        #expect(try cooked("'\\b\\f\\v'").unicodeScalars.map(\.value) == [0x08, 0x0C, 0x0B])
    }

    @Test("a malformed escape degrades to its literal characters")
    func malformedDegrades() throws {
        #expect(try cooked("'\\u12'") == "u12")
        #expect(try cooked("'\\xZ'") == "xZ")
    }
}

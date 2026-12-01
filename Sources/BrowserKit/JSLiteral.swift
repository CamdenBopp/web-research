// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  JSLiteral.swift
//  BrowserKit
//
//  Tolerant JavaScript-literal parser for framework state payloads
//  (`window.__INITIAL_STATE__ = {...}` and friends). Accepts JSON plus the
//  deviations real bundler output contains: single-quoted and backtick
//  strings, unquoted keys, trailing commas, comments, `undefined`, NaN and
//  Infinity. Produces JSONSerialization-compatible values ([String: Any],
//  [Any], String, NSNumber, NSNull) so downstream tree walks are uniform.
//
//  This is a data parser, not an evaluator: nothing is executed, and any
//  construct outside the literal grammar fails the parse cleanly.
//

import Foundation

enum JSLiteral {
    struct ParseError: Error {}

    /// Parse a single JS value literal. Returns nil on any syntax the
    /// tolerant grammar doesn't cover.
    static func parse(_ source: String) -> Any? {
        var parser = Parser(source)
        guard let value = try? parser.parseValue() else { return nil }
        parser.skipTrivia()
        return value
    }

    /// Scan `text` from `start` (which must point at `{` or `[`) to the
    /// matching close bracket, honoring strings, escapes, and comments.
    /// Returns the balanced slice, or nil if unterminated.
    static func balancedSlice(in text: [Character], from start: Int) -> String? {
        guard start < text.count, text[start] == "{" || text[start] == "[" else { return nil }
        var depth = 0
        var i = start
        while i < text.count {
            let c = text[i]
            switch c {
            case "{", "[":
                depth += 1
            case "}", "]":
                depth -= 1
                if depth == 0 { return String(text[start...i]) }
            case "\"", "'", "`":
                // Skip string contents.
                let quote = c
                i += 1
                while i < text.count {
                    if text[i] == "\\" { i += 1 }
                    else if text[i] == quote { break }
                    i += 1
                }
            case "/":
                if i + 1 < text.count {
                    if text[i + 1] == "/" {
                        while i < text.count, text[i] != "\n" { i += 1 }
                    } else if text[i + 1] == "*" {
                        i += 2
                        while i + 1 < text.count, !(text[i] == "*" && text[i + 1] == "/") { i += 1 }
                        i += 1
                    }
                }
            default:
                break
            }
            i += 1
        }
        return nil
    }

    private struct Parser {
        let chars: [Character]
        var pos = 0

        init(_ source: String) {
            chars = Array(source)
        }

        var current: Character? {
            pos < chars.count ? chars[pos] : nil
        }

        mutating func skipTrivia() {
            while pos < chars.count {
                let c = chars[pos]
                if c.isWhitespace {
                    pos += 1
                } else if c == "/", pos + 1 < chars.count, chars[pos + 1] == "/" {
                    while pos < chars.count, chars[pos] != "\n" { pos += 1 }
                } else if c == "/", pos + 1 < chars.count, chars[pos + 1] == "*" {
                    pos += 2
                    while pos + 1 < chars.count, !(chars[pos] == "*" && chars[pos + 1] == "/") { pos += 1 }
                    pos = min(pos + 2, chars.count)
                } else {
                    break
                }
            }
        }

        mutating func parseValue() throws -> Any {
            skipTrivia()
            guard let c = current else { throw ParseError() }
            switch c {
            case "{": return try parseObject()
            case "[": return try parseArray()
            case "\"", "'", "`": return try parseString()
            default:
                if c == "-" || c == "+" || c.isNumber || c == "." {
                    return try parseNumber()
                }
                return try parseWord()
            }
        }

        mutating func parseObject() throws -> [String: Any] {
            pos += 1 // {
            var result: [String: Any] = [:]
            while true {
                skipTrivia()
                guard let c = current else { throw ParseError() }
                if c == "}" { pos += 1; return result }
                if c == "," { pos += 1; continue }
                let key: String
                if c == "\"" || c == "'" || c == "`" {
                    key = try parseString()
                } else if c.isNumber || c == "-" {
                    key = try rawNumberText()
                } else {
                    key = try parseIdentifier()
                }
                skipTrivia()
                guard current == ":" else { throw ParseError() }
                pos += 1
                result[key] = try parseValue()
            }
        }

        mutating func parseArray() throws -> [Any] {
            pos += 1 // [
            var result: [Any] = []
            while true {
                skipTrivia()
                guard let c = current else { throw ParseError() }
                if c == "]" { pos += 1; return result }
                if c == "," { pos += 1; continue }
                result.append(try parseValue())
            }
        }

        mutating func parseString() throws -> String {
            guard let quote = current else { throw ParseError() }
            pos += 1
            var out = ""
            while pos < chars.count {
                let c = chars[pos]
                if c == quote {
                    pos += 1
                    return out
                }
                if c == "\\", pos + 1 < chars.count {
                    pos += 1
                    let escaped = chars[pos]
                    switch escaped {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "u":
                        if pos + 4 < chars.count,
                           let code = UInt32(String(chars[(pos + 1)...(pos + 4)]), radix: 16),
                           let scalar = Unicode.Scalar(code) {
                            out.append(Character(scalar))
                            pos += 4
                        }
                    case "x":
                        if pos + 2 < chars.count,
                           let code = UInt32(String(chars[(pos + 1)...(pos + 2)]), radix: 16),
                           let scalar = Unicode.Scalar(code) {
                            out.append(Character(scalar))
                            pos += 2
                        }
                    default:
                        out.append(escaped)
                    }
                    pos += 1
                } else {
                    out.append(c)
                    pos += 1
                }
            }
            throw ParseError()
        }

        mutating func rawNumberText() throws -> String {
            var out = ""
            while let c = current, c.isNumber || "+-.eExX".contains(c) || c.isHexDigit {
                out.append(c)
                pos += 1
            }
            if out.isEmpty { throw ParseError() }
            return out
        }

        mutating func parseNumber() throws -> Any {
            let text = try rawNumberText()
            if text.lowercased().hasPrefix("0x"), let hex = UInt64(text.dropFirst(2), radix: 16) {
                return NSNumber(value: hex)
            }
            if let i = Int64(text) { return NSNumber(value: i) }
            if let d = Double(text), d.isFinite { return NSNumber(value: d) }
            return NSNull()
        }

        mutating func parseIdentifier() throws -> String {
            var out = ""
            while let c = current, c.isLetter || c.isNumber || c == "_" || c == "$" {
                out.append(c)
                pos += 1
            }
            if out.isEmpty { throw ParseError() }
            return out
        }

        mutating func parseWord() throws -> Any {
            let word = try parseIdentifier()
            switch word {
            case "true": return NSNumber(value: true)
            case "false": return NSNumber(value: false)
            case "null", "undefined", "NaN", "Infinity": return NSNull()
            default:
                if word == "void" { return NSNull() }
                throw ParseError()
            }
        }
    }
}

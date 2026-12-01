// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// A hand-written lexer for a modern JS/TS subset. No JavaScript tooling is
/// involved — this is the first step toward the spec's Swift-native front end.
public struct Lexer {
    private let scalars: [Character]
    private var index = 0
    private var line = 1
    private var column = 1
    private var pendingDoc: String?
    /// The kind of the last token emitted — decides whether a `/` is division
    /// or the start of a regex literal.
    private var previousKind: Token.Kind?

    public init(_ source: String) {
        self.scalars = Array(source)
    }

    public mutating func tokenize() throws -> [Token] {
        var tokens: [Token] = []
        while true {
            let token = try next()
            tokens.append(token)
            previousKind = token.kind
            if case .eof = token.kind { break }
        }
        return tokens
    }

    // MARK: - Core

    private mutating func next() throws -> Token {
        skipTrivia()
        let startLine = line
        let startColumn = column
        let doc = pendingDoc
        pendingDoc = nil

        guard let ch = peek() else {
            return Token(kind: .eof, line: startLine, column: startColumn, doc: doc)
        }

        if ch.isLetter || ch == "_" || ch == "$" {
            return identifierOrKeyword(line: startLine, column: startColumn, doc: doc)
        }
        // A private class name `#x` (field or method). Lexed as the identifier "#x",
        // so `#x = 1` in a class body and `this.#x` parse as an ordinary named member
        // and store as a property keyed "#x" — private only by spelling, which is all
        // the extraction tier needs.
        if ch == "#", let next = peek(1), next.isLetter || next == "_" || next == "$" {
            advance() // consume '#'
            var text = "#"
            while let c = peek(), c.isLetter || c.isNumber || c == "_" || c == "$" { text.append(c); advance() }
            return Token(kind: .identifier(text), line: startLine, column: startColumn, doc: doc)
        }
        if ch.isNumber || (ch == "." && (peek(1)?.isNumber ?? false)) {
            return try number(line: startLine, column: startColumn, doc: doc)
        }
        if ch == "\"" || ch == "'" {
            return try string(quote: ch, line: startLine, column: startColumn, doc: doc)
        }
        if ch == "`" {
            return try templateLiteral(line: startLine, column: startColumn, doc: doc)
        }
        if ch == "/" && regexAllowed {
            return try regexLiteral(line: startLine, column: startColumn, doc: doc)
        }
        return try punctuation(line: startLine, column: startColumn, doc: doc)
    }

    /// A `/` is division when the previous token ends an expression (an operand,
    /// a closing bracket); anywhere else it opens a regex literal. Comments are
    /// consumed as trivia before this is consulted.
    private var regexAllowed: Bool {
        switch previousKind {
        case nil: return true
        case .identifier, .number, .string, .templateLiteral, .regex: return false
        case .keyword(.true), .keyword(.false), .keyword(.null), .keyword(.undefined), .keyword(.this): return false
        case .punct(")"), .punct("]"), .punct("}"): return false
        default: return true
        }
    }

    /// Lexes `/pattern/flags`. The pattern is kept verbatim (escapes intact) for
    /// the regex engine; a `/` inside a `[…]` class does not terminate it.
    private mutating func regexLiteral(line: Int, column: Int, doc: String?) throws -> Token {
        advance() // opening /
        var pattern = ""
        var inClass = false
        while let ch = peek(), ch != "\n" {
            if ch == "\\" {
                pattern.append(ch); advance()
                if let escaped = peek() { pattern.append(escaped); advance() }
                continue
            }
            if ch == "[" { inClass = true }
            else if ch == "]" { inClass = false }
            else if ch == "/" && !inClass {
                advance() // closing /
                var flags = ""
                while let flag = peek(), flag.isLetter { flags.append(flag); advance() }
                return Token(kind: .regex(pattern: pattern, flags: flags), line: line, column: column, doc: doc)
            }
            pattern.append(ch); advance()
        }
        throw CompilerError.lex("unterminated regular expression", line: line, column: column)
    }

    private mutating func identifierOrKeyword(line: Int, column: Int, doc: String?) -> Token {
        var text = ""
        while let ch = peek(), ch.isLetter || ch.isNumber || ch == "_" || ch == "$" {
            text.append(ch)
            advance()
        }
        if let keyword = Keyword(rawValue: text) {
            return Token(kind: .keyword(keyword), line: line, column: column, doc: doc)
        }
        return Token(kind: .identifier(text), line: line, column: column, doc: doc)
    }

    private mutating func number(line: Int, column: Int, doc: String?) throws -> Token {
        // Radix literals: 0x.. (hex), 0b.. (binary), 0o.. (octal).
        if peek() == "0", let prefix = peek(1), "xXbBoO".contains(prefix) {
            advance(); advance()
            let radix = (prefix == "x" || prefix == "X") ? 16 : (prefix == "b" || prefix == "B") ? 2 : 8
            var digits = ""
            while let ch = peek(), ch.isHexDigit || ch == "_" { if ch != "_" { digits.append(ch) }; advance() }
            guard let intValue = Int(digits, radix: radix) else {
                throw CompilerError.lex("invalid radix-\(radix) literal", line: line, column: column)
            }
            return Token(kind: .number(Double(intValue)), line: line, column: column, doc: doc)
        }

        var text = ""
        var seenDot = false
        while let ch = peek() {
            if ch.isNumber {
                text.append(ch); advance()
            } else if ch == "." && !seenDot {
                seenDot = true; text.append(ch); advance()
            } else if ch == "_" {
                advance() // numeric separator
            } else {
                break
            }
        }
        // Exponent: `e`/`E`, optional sign, one or more digits (`1e20`, `6.022e23`, `2.5e-3`).
        if let ch = peek(), ch == "e" || ch == "E" {
            var exponent = "e"
            advance()
            if let sign = peek(), sign == "+" || sign == "-" { exponent.append(sign); advance() }
            var expDigits = ""
            while let digit = peek(), digit.isNumber { expDigits.append(digit); advance() }
            guard !expDigits.isEmpty else {
                throw CompilerError.lex("invalid exponent in number \"\(text)e\"", line: line, column: column)
            }
            text += exponent + expDigits
        }
        guard let value = Double(text) else {
            throw CompilerError.lex("invalid number \"\(text)\"", line: line, column: column)
        }
        return Token(kind: .number(value), line: line, column: column, doc: doc)
    }

    private mutating func string(quote: Character, line: Int, column: Int, doc: String?) throws -> Token {
        advance() // opening quote
        var text = ""
        while let ch = peek() {
            if ch == quote { advance(); return Token(kind: .string(text), line: line, column: column, doc: doc) }
            if ch == "\\" {
                advance()
                if peek() == nil { break }
                text += scanStringEscape()
            } else {
                text.append(ch); advance()
            }
        }
        throw CompilerError.lex("unterminated string", line: line, column: column)
    }

    /// Lexes a template literal `` `text${expr}text` `` into cooked text chunks
    /// (quasis) and the raw JS source of each `${…}`. The expression sources are
    /// re-parsed by the parser, so nested strings and even nested template
    /// literals inside `${…}` are captured verbatim, with braces balanced.
    private mutating func templateLiteral(line: Int, column: Int, doc: String?) throws -> Token {
        advance() // opening backtick
        var quasis: [String] = []
        var expressions: [String] = []
        var quasi = ""
        while let ch = peek() {
            if ch == "`" {
                advance()
                quasis.append(quasi)
                return Token(kind: .templateLiteral(quasis: quasis, expressions: expressions),
                             line: line, column: column, doc: doc)
            }
            if ch == "\\" {
                advance()
                if peek() == nil { break }
                if peek() == "$" { quasi.append("$"); advance(); continue } // `\$` is a template-only escape
                quasi += scanStringEscape()
                continue
            }
            if ch == "$" && peek(1) == "{" {
                advance(); advance() // consume ${
                quasis.append(quasi)
                quasi = ""
                expressions.append(try templateExpressionSource())
                continue
            }
            quasi.append(ch)
            advance()
        }
        throw CompilerError.lex("unterminated template literal", line: line, column: column)
    }

    /// Decodes one escape sequence in a string or template literal. Precondition:
    /// the backslash is already consumed and `peek()` is the character after it.
    /// Consumes the escape (and any hex digits for `\xHH`, `\uHHHH`, `\u{…}`) and
    /// returns the cooked text. A `😀` surrogate pair is combined into its
    /// single scalar. An ill-formed `\x`/`\u` degrades to its literal characters, as
    /// lenient JS engines do, rather than throwing on minified third-party input.
    private mutating func scanStringEscape() -> String {
        guard let escaped = peek() else { return "" }
        switch escaped {
        case "n": advance(); return "\n"
        case "t": advance(); return "\t"
        case "r": advance(); return "\r"
        case "b": advance(); return "\u{08}" // backspace
        case "f": advance(); return "\u{0C}" // form feed
        case "v": advance(); return "\u{0B}" // vertical tab
        case "0": advance(); return "\0"
        case "\\": advance(); return "\\"
        case "'": advance(); return "'"
        case "\"": advance(); return "\""
        case "`": advance(); return "`"
        case "\n": advance(); return "" // line continuation
        case "\r": advance(); if peek() == "\n" { advance() }; return "" // \r or \r\n continuation
        case "x":
            advance() // consume x
            var hex = ""
            while hex.count < 2, let d = peek(), d.isHexDigit { hex.append(d); advance() }
            if hex.count == 2, let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) {
                return String(scalar)
            }
            return "x" + hex // malformed \x: keep literal
        case "u":
            advance() // consume u
            if peek() == "{" {
                advance() // consume {
                var hex = ""
                while let d = peek(), d.isHexDigit { hex.append(d); advance() }
                let closed = peek() == "}"
                if closed { advance() }
                if closed, let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) {
                    return String(scalar)
                }
                return "u{" + hex + (closed ? "}" : "") // malformed \u{…}: keep literal
            }
            var hex = ""
            while hex.count < 4, let d = peek(), d.isHexDigit { hex.append(d); advance() }
            guard hex.count == 4, let code = UInt32(hex, radix: 16) else { return "u" + hex }
            // A high surrogate may pair with a following `\uDC00…\uDFFF` low surrogate.
            if (0xD800...0xDBFF).contains(code), peek() == "\\", peek(1) == "u" {
                let savedIndex = index, savedLine = line, savedColumn = column
                advance(); advance() // consume \u
                var low = ""
                while low.count < 4, let d = peek(), d.isHexDigit { low.append(d); advance() }
                if low.count == 4, let lo = UInt32(low, radix: 16), (0xDC00...0xDFFF).contains(lo) {
                    let combined = 0x10000 + ((code - 0xD800) << 10) + (lo - 0xDC00)
                    if let scalar = Unicode.Scalar(combined) { return String(scalar) }
                }
                index = savedIndex; line = savedLine; column = savedColumn // not a pair: emit the high surrogate alone
            }
            if let scalar = Unicode.Scalar(code) { return String(scalar) }
            return "\u{FFFD}" // lone surrogate has no Swift scalar
        default:
            advance(); return String(escaped)
        }
    }

    /// Captures the raw source inside a `${ … }`, up to and consuming the matching
    /// `}`. Braces are balanced, and string / nested-template contents are skipped
    /// so their braces don't count.
    private mutating func templateExpressionSource() throws -> String {
        var source = ""
        var depth = 1
        while let ch = peek() {
            if ch == "{" { depth += 1; source.append(ch); advance(); continue }
            if ch == "}" {
                depth -= 1
                if depth == 0 { advance(); return source } // consume closing }
                source.append(ch); advance(); continue
            }
            if ch == "'" || ch == "\"" { source += scanRawString(quote: ch); continue }
            if ch == "`" { source += try scanRawTemplate(); continue }
            source.append(ch); advance()
        }
        throw CompilerError.lex("unterminated `${` in template literal", line: line, column: column)
    }

    /// Consumes a string literal verbatim (quotes and escapes intact) — used only
    /// to skip over a string while balancing a `${ … }`.
    private mutating func scanRawString(quote: Character) -> String {
        var raw = String(quote)
        advance() // opening quote
        while let ch = peek() {
            if ch == "\\" {
                raw.append(ch); advance()
                if let escaped = peek() { raw.append(escaped); advance() }
                continue
            }
            raw.append(ch); advance()
            if ch == quote { break }
        }
        return raw
    }

    /// Consumes a nested template literal verbatim, balancing its own `${ … }`.
    private mutating func scanRawTemplate() throws -> String {
        var raw = "`"
        advance() // opening backtick
        while let ch = peek() {
            if ch == "\\" {
                raw.append(ch); advance()
                if let escaped = peek() { raw.append(escaped); advance() }
                continue
            }
            if ch == "`" { raw.append(ch); advance(); return raw }
            if ch == "$" && peek(1) == "{" {
                raw += "${"; advance(); advance()
                raw += try templateExpressionSource() // consumes the closing }
                raw += "}"
                continue
            }
            raw.append(ch); advance()
        }
        throw CompilerError.lex("unterminated nested template literal", line: line, column: column)
    }

    /// The multi-character operators, longest first so `===` beats `==` beats `=`
    /// and `>>>=` beats `>>>` beats `>>` beats `>`. Maximal munch is by array order.
    private static let operators = [
        ">>>=",
        "===", "!==", "...", ">>>", "**=", "<<=", ">>=", "&&=", "||=", "??=",
        "==", "!=", "<=", ">=", "&&", "||", "??", "=>", "?.",
        "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "++", "--", "**", "<<", ">>",
        "+", "-", "*", "/", "%", "=", "<", ">", "!", "?", ":",
        "(", ")", "{", "}", "[", "]", ",", ";", ".", "&", "|", "^", "~",
    ]

    private mutating func punctuation(line: Int, column: Int, doc: String?) throws -> Token {
        for op in Self.operators where matches(op) {
            // `a ? .5 : b` is a ternary with a decimal, not optional chaining.
            if op == "?." && (peek(2)?.isNumber ?? false) { continue }
            for _ in op { advance() }
            return Token(kind: .punct(op), line: line, column: column, doc: doc)
        }
        let ch = peek().map(String.init) ?? "?"
        throw CompilerError.lex("unexpected character \"\(ch)\"", line: line, column: column)
    }

    // MARK: - Trivia

    private mutating func skipTrivia() {
        while let ch = peek() {
            if ch == " " || ch == "\t" || ch == "\r" || ch == "\n" {
                advance()
            } else if ch == "/" && peek(1) == "/" {
                while let c = peek(), c != "\n" { advance() }
            } else if ch == "/" && peek(1) == "*" {
                let isDoc = peek(2) == "*"
                advance(); advance() // consume /*
                var body = ""
                while let c = peek() {
                    if c == "*" && peek(1) == "/" { advance(); advance(); break }
                    body.append(c); advance()
                }
                if isDoc { pendingDoc = Self.cleanDoc(body) }
            } else {
                break
            }
        }
    }

    /// Strip the leading `*` gutter from a JSDoc block and trim it.
    private static func cleanDoc(_ body: String) -> String {
        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("*") { trimmed.removeFirst() }
            return trimmed.trimmingCharacters(in: .whitespaces)
        }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    // MARK: - Cursor

    private func peek(_ offset: Int = 0) -> Character? {
        let position = index + offset
        return position < scalars.count ? scalars[position] : nil
    }

    private func matches(_ text: String) -> Bool {
        let chars = Array(text)
        guard index + chars.count <= scalars.count else { return false }
        for (offset, ch) in chars.enumerated() where scalars[index + offset] != ch {
            return false
        }
        return true
    }

    private mutating func advance() {
        guard index < scalars.count else { return }
        if scalars[index] == "\n" { line += 1; column = 1 } else { column += 1 }
        index += 1
    }
}

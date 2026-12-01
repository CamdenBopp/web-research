// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
/// A lexical token from JS/TS source, with source position for diagnostics and
/// (later) source maps.
public struct Token: Equatable {
    public enum Kind: Equatable {
        case identifier(String)
        case keyword(Keyword)
        case number(Double)
        case string(String)
        /// A template literal (backtick string). `quasis` are the cooked text
        /// chunks; `expressions` are the raw JS source found in each `${…}`, in
        /// order. There is always one more quasi than expression, so the two
        /// interleave `quasi[0] expr[0] quasi[1] … expr[n-1] quasi[n]`.
        case templateLiteral(quasis: [String], expressions: [String])
        /// A regular-expression literal `/pattern/flags`, pattern kept verbatim.
        case regex(pattern: String, flags: String)
        /// Punctuation and operators, stored by their literal spelling (`+`, `===`, `=>`, `(`).
        case punct(String)
        case eof
    }

    public var kind: Kind
    public var line: Int
    public var column: Int
    /// A `/** … */` doc comment immediately preceding this token, if any.
    public var doc: String?
}

public enum Keyword: String, CaseIterable {
    case function, `return`, export, const, `let`, `var`
    case `if`, `else`, `while`, `for`
    case `true`, `false`, null, undefined
    case new, `throw`
    // Statement keywords added for the browser rendering tier. `typeof`, `void`,
    // `delete`, `instanceof`, `in`, and `of` stay contextual identifiers (like
    // `await`/`async`), so they never collide with property names or variables.
    case `do`, `switch`, `case`, `default`, `break`, `continue`
    case `try`, `catch`, finally, `class`, this, `super`
}

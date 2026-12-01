// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPValue.swift
//  BrowserKit
//
//  RMATP §2.2 (provider agnostic): the neutral value model every resource kind
//  is decoded into before inference. JSON, CSV/TSV, and anything a host adapter
//  can shape into objects/arrays share one representation, so the symbol table,
//  manifest, and executor never learn what produced a payload.
//
//  Object key order is preserved, and both parsing and serialization are
//  hand-rolled rather than delegated to JSONSerialization. That is deliberate:
//  address allocation walks the document in order, so unordered dictionaries
//  would allocate addresses in a process-dependent order and break §18.5
//  (byte-identical results across process restarts). It also keeps `true` from
//  arriving as an NSNumber indistinguishable from `1`.
//

import Foundation

// MARK: - Value

public enum RMATPValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case double(Double)
    case string(String)
    case array([RMATPValue])
    case object(RMATPObject)

    var isNull: Bool { if case .null = self { return true }; return false }

    var asDouble: Double? {
        switch self {
        case .integer(let i): return Double(i)
        case .double(let d): return d
        default: return nil
        }
    }

    var asString: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var asBool: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var asArray: [RMATPValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var asObject: RMATPObject? {
        if case .object(let o) = self { return o }
        return nil
    }

    /// Bridges to a JSONSerialization-compatible graph, for the places that
    /// still speak `[String: Any]` (Ollama request bodies, tool-call echoes).
    var foundationObject: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .integer(let i): return i
        case .double(let d): return d
        case .string(let s): return s
        case .array(let a): return a.map(\.foundationObject)
        case .object(let o):
            var dict: [String: Any] = [:]
            for (key, value) in o.entries { dict[key] = value.foundationObject }
            return dict
        }
    }

    /// Lossy scalar rendering used for enum domains, distinct counts, and
    /// `contains` predicates. Collections and objects have no scalar form.
    var scalarDescription: String? {
        switch self {
        case .null: return nil
        case .bool(let b): return b ? "true" : "false"
        case .integer(let i): return String(i)
        case .double(let d): return RMATPJSON.numberLiteral(d)
        case .string(let s): return s
        case .array, .object: return nil
        }
    }

    init(_ foundationObject: Any) {
        switch foundationObject {
        case is NSNull: self = .null
        case let value as Bool where type(of: foundationObject) == type(of: true): self = .bool(value)
        case let value as Int64: self = .integer(value)
        case let value as Int: self = .integer(Int64(value))
        case let value as Double: self = .double(value)
        case let value as String: self = .string(value)
        case let value as [Any]: self = .array(value.map(RMATPValue.init))
        case let value as [String: Any]:
            var object = RMATPObject()
            for key in value.keys.sorted() { object[key] = RMATPValue(value[key]!) }
            self = .object(object)
        default: self = .null
        }
    }
}

// MARK: - Ordered object

/// A JSON object that remembers the order its keys arrived in. Equality is
/// order-sensitive, which is what makes `observationShapeHash` (§4.2) able to
/// notice a genuinely different payload shape.
public struct RMATPObject: Sendable, Hashable {
    public private(set) var keys: [String] = []
    private var values: [String: RMATPValue] = [:]

    public init() {}

    public init(_ entries: [(String, RMATPValue)]) {
        for (key, value) in entries { self[key] = value }
    }

    public subscript(key: String) -> RMATPValue? {
        get { values[key] }
        set {
            if let newValue {
                if values[key] == nil { keys.append(key) }
                values[key] = newValue
            } else if values[key] != nil {
                keys.removeAll { $0 == key }
                values[key] = nil
            }
        }
    }

    public var entries: [(key: String, value: RMATPValue)] {
        keys.map { ($0, values[$0]!) }
    }

    public var count: Int { keys.count }
    public var isEmpty: Bool { keys.isEmpty }
}

// MARK: - JSON

public enum RMATPJSON {

    public enum ParseError: LocalizedError, Equatable {
        case unexpectedEnd
        case unexpectedByte(UInt8, offset: Int)
        case invalidNumber(offset: Int)
        case invalidEscape(offset: Int)
        case invalidUTF8
        case depthExceeded(Int)
        case trailingData(offset: Int)

        public var errorDescription: String? {
            switch self {
            case .unexpectedEnd: return "Unexpected end of JSON input."
            case .unexpectedByte(let byte, let offset):
                return "Unexpected character \"\(Character(UnicodeScalar(byte)))\" at offset \(offset)."
            case .invalidNumber(let offset): return "Malformed number at offset \(offset)."
            case .invalidEscape(let offset): return "Invalid string escape at offset \(offset)."
            case .invalidUTF8: return "Input is not valid UTF-8."
            case .depthExceeded(let limit): return "JSON nesting deeper than \(limit) levels."
            case .trailingData(let offset): return "Unexpected data after top-level value at offset \(offset)."
            }
        }
    }

    /// §16: traversal depth is bounded during parsing, before inference ever
    /// sees the document.
    static let maxParseDepth = 64

    public static func parse(_ data: Data) throws -> RMATPValue {
        var parser = Parser(bytes: [UInt8](data))
        let value = try parser.parseDocument()
        return value
    }

    public static func parse(_ string: String) throws -> RMATPValue {
        try parse(Data(string.utf8))
    }

    /// Deterministic serializer: insertion order, no whitespace jitter, and a
    /// number literal form that round-trips. §18.5 leans on this.
    public static func encode(_ value: RMATPValue, pretty: Bool = false) -> String {
        var out = ""
        write(value, into: &out, indent: pretty ? 0 : nil)
        return out
    }

    private static func write(_ value: RMATPValue, into out: inout String, indent: Int?) {
        switch value {
        case .null: out += "null"
        case .bool(let b): out += b ? "true" : "false"
        case .integer(let i): out += String(i)
        case .double(let d): out += numberLiteral(d)
        case .string(let s): writeString(s, into: &out)
        case .array(let items):
            if items.isEmpty { out += "[]"; return }
            out += "["
            for (index, item) in items.enumerated() {
                if index > 0 { out += "," }
                if let indent { out += "\n" + String(repeating: "  ", count: indent + 1) }
                write(item, into: &out, indent: indent.map { $0 + 1 })
            }
            if let indent { out += "\n" + String(repeating: "  ", count: indent) }
            out += "]"
        case .object(let object):
            if object.isEmpty { out += "{}"; return }
            out += "{"
            for (index, entry) in object.entries.enumerated() {
                if index > 0 { out += "," }
                if let indent { out += "\n" + String(repeating: "  ", count: indent + 1) }
                writeString(entry.key, into: &out)
                out += pretty(indent) ? ": " : ":"
                write(entry.value, into: &out, indent: indent.map { $0 + 1 })
            }
            if let indent { out += "\n" + String(repeating: "  ", count: indent) }
            out += "}"
        }
    }

    private static func pretty(_ indent: Int?) -> Bool { indent != nil }

    private static func writeString(_ string: String, into out: inout String) {
        out += "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
    }

    /// Shortest literal that reads back as the same `Double`, with integral
    /// values rendered without a decimal point.
    static func numberLiteral(_ value: Double) -> String {
        guard value.isFinite else { return "null" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }

    // MARK: Recursive-descent parser

    private struct Parser {
        let bytes: [UInt8]
        var offset = 0

        mutating func parseDocument() throws -> RMATPValue {
            skipWhitespace()
            let value = try parseValue(depth: 0)
            skipWhitespace()
            guard offset >= bytes.count else { throw ParseError.trailingData(offset: offset) }
            return value
        }

        mutating func parseValue(depth: Int) throws -> RMATPValue {
            guard depth <= RMATPJSON.maxParseDepth else { throw ParseError.depthExceeded(RMATPJSON.maxParseDepth) }
            guard offset < bytes.count else { throw ParseError.unexpectedEnd }

            switch bytes[offset] {
            case UInt8(ascii: "{"): return try parseObject(depth: depth)
            case UInt8(ascii: "["): return try parseArray(depth: depth)
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try parseNumber()
            }
        }

        mutating func parseObject(depth: Int) throws -> RMATPValue {
            offset += 1 // {
            var object = RMATPObject()
            skipWhitespace()
            if peek() == UInt8(ascii: "}") { offset += 1; return .object(object) }

            while true {
                skipWhitespace()
                guard peek() == UInt8(ascii: "\"") else {
                    throw ParseError.unexpectedByte(peek() ?? 0, offset: offset)
                }
                let key = try parseString()
                skipWhitespace()
                guard peek() == UInt8(ascii: ":") else {
                    throw ParseError.unexpectedByte(peek() ?? 0, offset: offset)
                }
                offset += 1
                skipWhitespace()
                object[key] = try parseValue(depth: depth + 1)
                skipWhitespace()
                switch peek() {
                case UInt8(ascii: ","): offset += 1
                case UInt8(ascii: "}"): offset += 1; return .object(object)
                case let byte?: throw ParseError.unexpectedByte(byte, offset: offset)
                case nil: throw ParseError.unexpectedEnd
                }
            }
        }

        mutating func parseArray(depth: Int) throws -> RMATPValue {
            offset += 1 // [
            var items: [RMATPValue] = []
            skipWhitespace()
            if peek() == UInt8(ascii: "]") { offset += 1; return .array(items) }

            while true {
                skipWhitespace()
                items.append(try parseValue(depth: depth + 1))
                skipWhitespace()
                switch peek() {
                case UInt8(ascii: ","): offset += 1
                case UInt8(ascii: "]"): offset += 1; return .array(items)
                case let byte?: throw ParseError.unexpectedByte(byte, offset: offset)
                case nil: throw ParseError.unexpectedEnd
                }
            }
        }

        mutating func parseString() throws -> String {
            offset += 1 // opening quote
            var scalars = String.UnicodeScalarView()
            var literal: [UInt8] = []

            func flushLiteral() throws {
                guard !literal.isEmpty else { return }
                guard let chunk = String(bytes: literal, encoding: .utf8) else { throw ParseError.invalidUTF8 }
                scalars.append(contentsOf: chunk.unicodeScalars)
                literal.removeAll(keepingCapacity: true)
            }

            while offset < bytes.count {
                let byte = bytes[offset]
                if byte == UInt8(ascii: "\"") {
                    offset += 1
                    try flushLiteral()
                    return String(scalars)
                }
                if byte == UInt8(ascii: "\\") {
                    try flushLiteral()
                    offset += 1
                    guard offset < bytes.count else { throw ParseError.unexpectedEnd }
                    let escape = bytes[offset]
                    offset += 1
                    switch escape {
                    case UInt8(ascii: "\""): scalars.append("\"")
                    case UInt8(ascii: "\\"): scalars.append("\\")
                    case UInt8(ascii: "/"): scalars.append("/")
                    case UInt8(ascii: "b"): scalars.append(UnicodeScalar(8))
                    case UInt8(ascii: "f"): scalars.append(UnicodeScalar(12))
                    case UInt8(ascii: "n"): scalars.append("\n")
                    case UInt8(ascii: "r"): scalars.append("\r")
                    case UInt8(ascii: "t"): scalars.append("\t")
                    case UInt8(ascii: "u"): scalars.append(try parseUnicodeEscape())
                    default: throw ParseError.invalidEscape(offset: offset - 1)
                    }
                    continue
                }
                literal.append(byte)
                offset += 1
            }
            throw ParseError.unexpectedEnd
        }

        /// Handles surrogate pairs; a lone surrogate becomes U+FFFD rather than
        /// failing the whole document, since real-world payloads contain them.
        mutating func parseUnicodeEscape() throws -> UnicodeScalar {
            let high = try parseHexQuad()
            if high >= 0xD800, high <= 0xDBFF,
               offset + 1 < bytes.count,
               bytes[offset] == UInt8(ascii: "\\"), bytes[offset + 1] == UInt8(ascii: "u") {
                let mark = offset
                offset += 2
                let low = try parseHexQuad()
                if low >= 0xDC00, low <= 0xDFFF {
                    let combined = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                    return UnicodeScalar(combined) ?? "\u{FFFD}"
                }
                offset = mark
            }
            return UnicodeScalar(high) ?? "\u{FFFD}"
        }

        mutating func parseHexQuad() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw ParseError.unexpectedEnd }
            var value: UInt32 = 0
            for _ in 0..<4 {
                let byte = bytes[offset]
                let digit: UInt32
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = UInt32(byte - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = UInt32(byte - UInt8(ascii: "a")) + 10
                case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = UInt32(byte - UInt8(ascii: "A")) + 10
                default: throw ParseError.invalidEscape(offset: offset)
                }
                value = value << 4 | digit
                offset += 1
            }
            return value
        }

        mutating func parseNumber() throws -> RMATPValue {
            let start = offset
            if peek() == UInt8(ascii: "-") { offset += 1 }
            var isInteger = true
            while let byte = peek() {
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): offset += 1
                case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"),
                     UInt8(ascii: "+"), UInt8(ascii: "-"):
                    isInteger = false
                    offset += 1
                default:
                    return try finishNumber(start: start, isInteger: isInteger)
                }
            }
            return try finishNumber(start: start, isInteger: isInteger)
        }

        func finishNumber(start: Int, isInteger: Bool) throws -> RMATPValue {
            guard offset > start,
                  let text = String(bytes: bytes[start..<offset], encoding: .utf8)
            else { throw ParseError.invalidNumber(offset: start) }

            if isInteger, let integer = Int64(text) { return .integer(integer) }
            guard let double = Double(text) else { throw ParseError.invalidNumber(offset: start) }
            return .double(double)
        }

        mutating func expect(_ literal: String) throws {
            for byte in literal.utf8 {
                guard offset < bytes.count, bytes[offset] == byte else {
                    throw ParseError.unexpectedByte(peek() ?? 0, offset: offset)
                }
                offset += 1
            }
        }

        func peek() -> UInt8? { offset < bytes.count ? bytes[offset] : nil }

        mutating func skipWhitespace() {
            while let byte = peek(), byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                offset += 1
            }
        }
    }
}

// MARK: - Delimited text

/// RFC 4180-ish CSV/TSV decoding. Rows land under a synthetic `rows` key so the
/// document has an addressable root object (§4.4 paths need a named root) and
/// the body becomes an ordinary collection.
public enum RMATPDelimitedText {

    public static func parse(_ text: String, delimiter: Character = ",") -> RMATPValue {
        let records = records(in: text, delimiter: delimiter)
        guard let header = records.first, !header.isEmpty else {
            return .object(RMATPObject([("rows", .array([]))]))
        }

        // Duplicate or blank column names would collide in the symbol table;
        // disambiguate positionally rather than dropping data.
        var seen: [String: Int] = [:]
        let columns: [String] = header.enumerated().map { index, raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let base = trimmed.isEmpty ? "column\(index + 1)" : trimmed
            let count = (seen[base] ?? 0) + 1
            seen[base] = count
            return count == 1 ? base : "\(base)_\(count)"
        }

        var rows: [RMATPValue] = []
        rows.reserveCapacity(max(0, records.count - 1))
        for record in records.dropFirst() {
            if record.count == 1, record[0].isEmpty { continue } // blank line
            var object = RMATPObject()
            for (index, column) in columns.enumerated() {
                object[column] = index < record.count ? scalar(from: record[index]) : .null
            }
            rows.append(.object(object))
        }
        return .object(RMATPObject([("rows", .array(rows))]))
    }

    /// Leading-zero and plus-prefixed strings stay strings — zip codes and
    /// phone numbers are not numbers, and silently making them numeric would
    /// corrupt them before the model ever sees the manifest.
    static func scalar(from field: String) -> RMATPValue {
        let trimmed = field.trimmingCharacters(in: .whitespaces)
        switch trimmed.lowercased() {
        case "": return .string("")
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null", "nil", "na", "n/a": return .null
        default: break
        }

        let digits = trimmed.hasPrefix("-") ? String(trimmed.dropFirst()) : trimmed
        let hasLeadingZero = digits.count > 1 && digits.hasPrefix("0") && !digits.hasPrefix("0.")
        if !hasLeadingZero, !trimmed.hasPrefix("+") {
            if let integer = Int64(trimmed) { return .integer(integer) }
            if digits.allSatisfy({ $0.isNumber || $0 == "." }), digits.contains("."),
               let double = Double(trimmed) {
                return .double(double)
            }
        }
        return .string(field)
    }

    static func records(in text: String, delimiter: Character) -> [[String]] {
        var records: [[String]] = []
        var record: [String] = []
        var field = ""
        var inQuotes = false
        var iterator = text.makeIterator()

        // Straight-line scan. The only lookahead is inside a quoted field,
        // where `""` means an escaped quote rather than the field's end.
        var current = iterator.next()
        while let character = current {
            if inQuotes {
                if character == "\"" {
                    let lookahead = iterator.next()
                    if lookahead == "\"" {
                        field.append("\"")
                        current = iterator.next()
                    } else {
                        inQuotes = false
                        current = lookahead
                    }
                } else {
                    field.append(character)
                    current = iterator.next()
                }
                continue
            }

            switch character {
            case "\"" where field.isEmpty:
                inQuotes = true
                current = iterator.next()
            case delimiter:
                record.append(field)
                field = ""
                current = iterator.next()
            case "\n":
                record.append(field)
                records.append(record)
                record = []
                field = ""
                current = iterator.next()
            case "\r":
                current = iterator.next()
            default:
                field.append(character)
                current = iterator.next()
            }
        }
        if !field.isEmpty || !record.isEmpty {
            record.append(field)
            records.append(record)
        }
        return records
    }
}

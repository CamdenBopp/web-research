// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPIdentity.swift
//  BrowserKit
//
//  RMATP §4: the four identities that must never be conflated — namespace,
//  schema, manifest, resource — plus canonical paths (§4.4) and the binding-key
//  derivation (§4.3) that decides which fetches share a symbol table.
//
//  Hashing is FNV-1a rather than Swift's `Hasher`, which is seeded randomly per
//  process. A namespace id that changed on every launch would mint a fresh
//  symbol table each run, and §18.5 requires stability across process restarts.
//

import Foundation

// MARK: - Stable hashing

enum StableHash {
    static func fnv1a(_ string: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    /// Short hex digest used for the ids and hashes the model and logs see.
    static func digest(_ string: String, length: Int = 8) -> String {
        String(String(format: "%016lx", fnv1a(string)).prefix(length))
    }

    static func digest(_ parts: [String], length: Int = 8) -> String {
        digest(parts.joined(separator: "\u{1F}"), length: length)
    }
}

// MARK: - Identifiers

public typealias Address = UInt64

public struct NamespaceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

public struct ResourceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

public struct OverlayID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }
}

// MARK: - Canonical paths (§4.4)

/// The structural location an address denotes. Equality is byte-identical
/// segment sequences — address allocation is keyed on exactly this, so any
/// normalization here would silently merge two distinct fields into one
/// address, which is the §2.7 violation the whole design exists to prevent.
public struct CanonicalPath: Hashable, Sendable, Codable, CustomStringConvertible {

    public enum Segment: Hashable, Sendable, Codable {
        /// An ordinary object key.
        case key(String)
        /// A key whose value is a collection: rendered `key[]`.
        case collection(String)
        /// The synthetic field holding a map-shaped object's key (§5.5).
        case mapKey
    }

    public var segments: [Segment]

    public init(_ segments: [Segment]) { self.segments = segments }

    public init() { self.segments = [] }

    public func appending(_ segment: Segment) -> CanonicalPath {
        CanonicalPath(segments + [segment])
    }

    /// Re-labels the trailing segment as a collection once inference discovers
    /// the value is an array of objects or a map-shaped object.
    func markingLastAsCollection() -> CanonicalPath {
        guard case .key(let name)? = segments.last else { return self }
        return CanonicalPath(segments.dropLast() + [.collection(name)])
    }

    public var isCollection: Bool {
        if case .collection? = segments.last { return true }
        return false
    }

    /// The leaf name a manifest listing shows. Nested leaves keep the tail of
    /// their path (`dewpoint.value`) so two sibling `value` keys stay legible.
    public var displayName: String {
        guard let last = segments.last else { return "" }
        switch last {
        case .key(let name), .collection(let name): return name
        case .mapKey: return "$key"
        }
    }

    /// Segments relative to `parent`, or nil when `parent` is not a prefix.
    func relative(to parent: CanonicalPath) -> [Segment]? {
        guard segments.count >= parent.segments.count,
              Array(segments.prefix(parent.segments.count)) == parent.segments
        else { return nil }
        return Array(segments.dropFirst(parent.segments.count))
    }

    func hasPrefix(_ parent: CanonicalPath) -> Bool { relative(to: parent) != nil }

    public var description: String {
        segments.map(Self.render).joined(separator: ".")
    }

    private static func render(_ segment: Segment) -> String {
        switch segment {
        case .key(let name): return quoteIfNeeded(name)
        case .collection(let name): return quoteIfNeeded(name) + "[]"
        case .mapKey: return "$key"
        }
    }

    /// Keys that are not valid unquoted identifiers must be quoted. The
    /// unquoted set is deliberately permissive — `@context` and `kebab-case`
    /// are ordinary JSON keys and quoting them would only add noise.
    static func quoteIfNeeded(_ key: String) -> String {
        let reserved: Set<Character> = [".", "\"", "[", "]", "$"]
        let needsQuoting = key.isEmpty
            || key.contains(where: { reserved.contains($0) || $0.isWhitespace })
        guard needsQuoting else { return key }
        let escaped = key
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    // MARK: Parsing

    public enum PathError: LocalizedError, Equatable {
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case .malformed(let text): return "Malformed canonical path \"\(text)\"."
            }
        }
    }

    /// Parses the textual form. Overlays (§14) key their field definitions by
    /// path string, so this is the inverse of `description` and must round-trip.
    public init(parsing text: String) throws {
        var segments: [Segment] = []
        let characters = Array(text)
        var index = 0

        while index < characters.count {
            var name = ""
            var quoted = false

            if characters[index] == "\"" {
                quoted = true
                index += 1
                while index < characters.count {
                    let character = characters[index]
                    if character == "\\", index + 1 < characters.count {
                        name.append(characters[index + 1])
                        index += 2
                        continue
                    }
                    if character == "\"" { index += 1; break }
                    name.append(character)
                    index += 1
                }
            } else {
                while index < characters.count, characters[index] != ".", characters[index] != "[" {
                    name.append(characters[index])
                    index += 1
                }
            }

            var isCollection = false
            if index + 1 < characters.count, characters[index] == "[", characters[index + 1] == "]" {
                isCollection = true
                index += 2
            }

            if !quoted, name == "$key", !isCollection {
                segments.append(.mapKey)
            } else {
                guard !name.isEmpty else { throw PathError.malformed(text) }
                segments.append(isCollection ? .collection(name) : .key(name))
            }

            if index < characters.count {
                guard characters[index] == "." else { throw PathError.malformed(text) }
                index += 1
                guard index < characters.count else { throw PathError.malformed(text) }
            }
        }

        guard !segments.isEmpty else { throw PathError.malformed(text) }
        self.segments = segments
    }
}

// MARK: - Binding keys (§4.3)

/// What decides that two fetches describe the same schema. Too narrow and every
/// grid point mints its own symbol table so no cache ever hits; too broad and
/// unrelated schemas merge into one bloated table.
public enum BindingKey: Hashable, Sendable {
    case http(scheme: String, host: String, pathPattern: String)
    case sql(connection: String, normalizedQuery: String)
    case file(mimeType: String, logicalName: String)
    /// Caller-supplied. REQUIRED for streamed or synthetic resources.
    case explicit(String)

    var canonicalString: String {
        switch self {
        case .http(let scheme, let host, let pathPattern):
            return "http|\(scheme)|\(host)|\(pathPattern)"
        case .sql(let connection, let query):
            return "sql|\(connection)|\(query)"
        case .file(let mimeType, let logicalName):
            return "file|\(mimeType)|\(logicalName)"
        case .explicit(let key):
            return "explicit|\(key)"
        }
    }

    /// A short readable tail for the namespace id, so logs and manifests carry
    /// something a human can recognise.
    var slug: String {
        let source: String
        switch self {
        case .http(_, let host, let pathPattern):
            source = host + pathPattern
        case .sql(let connection, _):
            source = connection
        case .file(_, let logicalName):
            source = logicalName
        case .explicit(let key):
            source = key
        }
        let allowed = source.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "_"
        }
        var slug = String(allowed)
        while slug.contains("__") { slug = slug.replacingOccurrences(of: "__", with: "_") }
        return String(slug.drop(while: { $0 == "_" }).prefix(48))
    }

    public var namespaceID: NamespaceID {
        NamespaceID("ns_\(slug)_\(StableHash.digest(canonicalString, length: 6))")
    }

    // MARK: HTTP defaults

    /// Default HTTP binding key: scheme + host + path *pattern*, with volatile
    /// segments wildcarded. This is what lets `/gridpoints/ILN/85,71/forecast/hourly`
    /// and `/gridpoints/PBZ/40,60/forecast/hourly` share one symbol table.
    /// Query parameters are excluded unless declared significant.
    public static func http(for url: URL, significantQueryItems: Set<String> = []) -> BindingKey {
        let scheme = (url.scheme ?? "https").lowercased()
        let host = (url.host ?? "").lowercased()
        var pattern = url.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(normalizeSegment)
            .joined(separator: "/")
        pattern = "/" + pattern

        if !significantQueryItems.isEmpty,
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = components.queryItems {
            let significant = items
                .filter { significantQueryItems.contains($0.name) }
                .sorted { $0.name < $1.name }
                .map { "\($0.name)=\($0.value ?? "")" }
            if !significant.isEmpty {
                pattern += "?" + significant.joined(separator: "&")
            }
        }

        return .http(scheme: scheme, host: host, pathPattern: pattern)
    }

    /// Normalization rules, documented as §4.3 requires:
    /// a segment is wildcarded when it is entirely numeric, a UUID, a
    /// coordinate pair (`85,71`), a long hex/opaque token, or a date.
    static func normalizeSegment(_ segment: Substring) -> String {
        let text = String(segment)
        guard !text.isEmpty else { return text }

        let isNumeric = text.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" } && text.contains(where: \.isNumber)
        if isNumeric { return "*" }

        let isCoordinatePair = text.contains(",") && text.split(separator: ",").allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isNumber || $0 == "." || $0 == "-" || $0 == "+" }
        }
        if isCoordinatePair { return "*" }

        if isUUID(text) { return "*" }
        if isDateLike(text) { return "*" }

        // Long opaque tokens (session ids, content hashes) are data, not schema.
        let hexish = text.allSatisfy { $0.isHexDigit }
        if hexish, text.count >= 12 { return "*" }
        if text.count >= 24, text.contains(where: \.isNumber), text.contains(where: \.isLetter) { return "*" }

        return text
    }

    static func isUUID(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 5 else { return false }
        let lengths = [8, 4, 4, 4, 12]
        for (part, length) in zip(parts, lengths) {
            guard part.count == length, part.allSatisfy(\.isHexDigit) else { return false }
        }
        return true
    }

    static func isDateLike(_ text: String) -> Bool {
        let parts = text.split(separator: "-")
        guard parts.count == 3 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isNumber) } && parts[0].count == 4
    }
}

// MARK: - Resource identity (§4.2)

/// One fetched payload. `contentHash` covers the bytes; it deliberately does
/// not participate in manifest reuse, since values changing hourly must not
/// invalidate a schema that changes every few years.
public struct ResourceIdentity: Sendable, Hashable {
    public let id: ResourceID
    public let namespace: NamespaceID
    public let contentHash: String
    public let fetchedAt: Date
    public let sourceURL: URL?

    init(namespace: NamespaceID, contentHash: String, fetchedAt: Date, sourceURL: URL?) {
        self.namespace = namespace
        self.contentHash = contentHash
        self.fetchedAt = fetchedAt
        self.sourceURL = sourceURL

        let stamp = ResourceIdentity.stampFormatter.string(from: fetchedAt)
        self.id = ResourceID("res_\(stamp)_\(contentHash.prefix(4))")
    }

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmm'Z'"
        return formatter
    }()
}

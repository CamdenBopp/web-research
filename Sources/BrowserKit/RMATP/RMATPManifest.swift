// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPManifest.swift
//  BrowserKit
//
//  RMATP §6: the model-facing rendering of a schema revision. The manifest is
//  what the model reads *instead of* the payload; it never contains the
//  resource and is bounded independently of resource size.
//
//  The governing tradeoff is §6.1: discoverability must be complete, richness
//  may be partial. A model that cannot see that a field exists cannot ask for
//  it and cannot know it should ask a different question; a model that cannot
//  see a distribution can request that in one more call. So for a 437-column
//  table the name index stays whole and the rich metadata is what gets capped —
//  and the index is never paginated, because that just makes the model guess
//  which page holds what it needs (§6.8).
//

import Foundation

// MARK: - Manifest

public struct RMATPManifest: Sendable {
    public let id: String
    public let namespace: NamespaceID
    public let schemaRevision: Int
    public let symbolTableHash: String
    public let resource: ResourceID
    public let kind: String
    public let fieldCount: Int
    public let richMetadataCount: Int
    public let collections: [CollectionEntry]
    public let fields: [FieldEntry]
    public let capabilities: RMATPCapabilities
    public let presentationContext: PresentationContext
    /// True when the complete name index did not fit and search is the only
    /// discovery path (§6.8).
    public let indexTruncated: Bool

    public struct CollectionEntry: Sendable {
        public let address: Address
        public let path: String
        public let name: String
        public let rows: Int
        public let primary: Bool
        public let mapShaped: Bool
    }

    /// One listed field. `metadata` is present only for the fields that fit
    /// inside `maxRichMetadataEntries`; the rest are name-index only and can be
    /// promoted with `inspect`.
    public struct FieldEntry: Sendable {
        public let address: Address
        public let path: String
        public let name: String
        public let collection: Address?
        public let depth: Int
        public let lifecycle: FieldLifecycle
        public let origin: FieldOrigin
        public let types: [String]
        public let nullable: Bool
        public let shapeUnstable: Bool
        public let semanticType: String?
        public let canonicalUnit: String?
        public let description: String?
        public let supportedUnits: [String]
        public let supportedFormats: [String]
        public let supportedPredicates: [String]
        public let observation: FieldObservation?
        public let hasRichMetadata: Bool

        var metadataJSON: RMATPValue {
            var object = RMATPObject()
            object["address"] = .integer(Int64(address))
            object["path"] = .string(path)
            object["name"] = .string(name)
            if let collection { object["collection"] = .integer(Int64(collection)) }
            object["type"] = .array(types.map { .string($0) })
            object["nullable"] = .bool(nullable)
            if shapeUnstable { object["shapeUnstable"] = .bool(true) }
            if let semanticType { object["semanticType"] = .string(semanticType) }
            if let canonicalUnit { object["canonicalUnit"] = .string(canonicalUnit) }
            object["lifecycle"] = .string(lifecycle.rawValue)
            if origin == .overlay { object["origin"] = .string("overlay") }
            if let description { object["description"] = .string(description) }
            if !supportedUnits.isEmpty { object["supportedUnits"] = .array(supportedUnits.map { .string($0) }) }
            object["supportedFormats"] = .array(supportedFormats.map { .string($0) })
            object["supportedPredicates"] = .array(supportedPredicates.map { .string($0) })
            if let observation { object["observed"] = observation.jsonValue }
            return .object(object)
        }
    }

    // MARK: Structured form (§6.2)

    public var jsonValue: RMATPValue {
        var object = RMATPObject()
        object["manifest"] = .string(id)
        object["namespace"] = .string(namespace.rawValue)
        object["schemaRevision"] = .integer(Int64(schemaRevision))
        object["symbolTableHash"] = .string(symbolTableHash)
        object["resource"] = .string(resource.rawValue)
        object["kind"] = .string(kind)
        object["fieldCount"] = .integer(Int64(fieldCount))
        object["richMetadataCount"] = .integer(Int64(richMetadataCount))
        object["collections"] = .array(collections.map { entry in
            var collection = RMATPObject()
            collection["address"] = .integer(Int64(entry.address))
            collection["path"] = .string(entry.path)
            collection["name"] = .string(entry.name)
            collection["rows"] = .integer(Int64(entry.rows))
            if entry.primary { collection["primary"] = .bool(true) }
            if entry.mapShaped { collection["keysAreData"] = .bool(true) }
            return .object(collection)
        })
        object["capabilities"] = capabilities.jsonValue
        object["presentationContext"] = presentationContext.jsonValue
        return .object(object)
    }

    // MARK: Listing (§6.3)

    /// The model-facing surface. Addresses are opaque, so the *layout* carries
    /// containment — indentation and the collection header do the work the
    /// address deliberately cannot. Canonical paths are shown too, since the
    /// cost is small and the debugging value is large.
    public func listing(includePaths: Bool = false) -> String {
        var lines: [String] = []
        lines.append("\(namespace.rawValue) · schema r\(schemaRevision) · \(resource.rawValue)")

        let primary = collections.first(where: \.primary)
        var header = "\(fieldCount) fields"
        if richMetadataCount < fieldCount {
            header += " · rich metadata for \(richMetadataCount) · inspect(address) for the rest"
        }
        if let primary {
            header += " · primary collection \(primary.address) (\(primary.rows) rows)"
        }
        lines.append(header)
        if indexTruncated {
            lines.append("Field index exceeded \(RMATPBounds.maxListedPaths) entries — use search_fields to locate fields.")
        }
        lines.append("")

        // Root-scoped fields first, then one block per collection.
        let rootFields = fields.filter { $0.collection == nil }
        if !rootFields.isEmpty {
            for field in rootFields { lines.append(line(for: field, indent: 1, includePaths: includePaths)) }
            lines.append("")
        }

        for collection in collections {
            var title = "\(collection.path) — \(collection.rows) rows — collection \(collection.address)"
            if collection.primary { title += " — primary" }
            if collection.mapShaped { title += " — keys are data" }
            lines.append(title)

            let members = fields.filter { $0.collection == collection.address }
            for field in members {
                lines.append(line(for: field, indent: 1, includePaths: includePaths))
            }
            lines.append("")
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func line(for field: FieldEntry, indent: Int, includePaths: Bool) -> String {
        let addressColumn = String(field.address).leftPadded(to: 6)
        let name = includePaths ? field.path : field.name
        var line = "\(String(repeating: "  ", count: indent))\(addressColumn)  \(name.rightPadded(to: 34))"

        var descriptors: [String] = []
        if let semanticType = field.semanticType {
            var descriptor = semanticType
            if let unit = field.canonicalUnit { descriptor += ", \(unit)" }
            descriptors.append(descriptor)
        } else {
            descriptors.append(field.types.filter { $0 != "null" }.sorted().joined(separator: "|"))
        }
        if field.nullable { descriptors.append("nullable") }
        if field.shapeUnstable { descriptors.append("shapeUnstable") }
        switch field.lifecycle {
        case .dormant: descriptors.append("absent in this resource")
        case .retired: descriptors.append("retired")
        case .active: break
        }
        if field.origin == .overlay { descriptors.append("overlay") }
        if let summary = field.observation?.listingSummary(semanticType: nil) {
            descriptors.append(summary)
        }
        if let description = field.description {
            descriptors.append(description)
        }

        line += descriptors.joined(separator: " · ")
        return line
    }
}

// MARK: - Manifest building

enum RMATPManifestBuilder {

    static func build(
        schema: RMATPSchema,
        resource: StoredResource,
        capabilities: RMATPCapabilities,
        presentationContext: PresentationContext,
        richMetadataLimit: Int = RMATPBounds.maxRichMetadataEntries
    ) -> RMATPManifest {
        let observations = resource.observation
        let symbols = schema.symbolTable.orderedSymbols.filter { !$0.hidden && !$0.schema.sensitive }

        let collections = symbols.filter(\.isCollection).map { symbol in
            RMATPManifest.CollectionEntry(
                address: symbol.address,
                path: symbol.canonicalPath.description,
                name: symbol.displayName,
                rows: observations.collectionRowCounts[symbol.address] ?? 0,
                primary: schema.primaryCollection == symbol.address,
                mapShaped: symbol.canonicalPath.segments.contains(.mapKey)
                    || schema.symbolTable.symbols.values.contains {
                        $0.parentCollection == symbol.address && $0.canonicalPath.segments.last == .mapKey
                    }
            )
        }

        // §6.6: the complete name index always ships; rich metadata is what
        // gets bounded. Fields inside the primary collection are the most
        // likely to be projected, so they get the metadata budget first.
        let listable = symbols.filter { !$0.isCollection }
        let indexTruncated = listable.count > RMATPBounds.maxListedPaths
        let listed = Array(listable.prefix(RMATPBounds.maxListedPaths))

        let richOrder = listed.sorted { lhs, rhs in
            let leftPrimary = lhs.parentCollection == schema.primaryCollection
            let rightPrimary = rhs.parentCollection == schema.primaryCollection
            if leftPrimary != rightPrimary { return leftPrimary }
            return lhs.address < rhs.address
        }
        let richAddresses = Set(richOrder.prefix(richMetadataLimit).map(\.address))

        let fields = listed.map { symbol in
            entry(for: symbol,
                  schema: schema,
                  observation: observations.summaries[symbol.address],
                  rich: richAddresses.contains(symbol.address))
        }

        let id = "man_\(schema.namespace.rawValue.dropFirst(3))_r\(schema.revision)"
        return RMATPManifest(
            id: id,
            namespace: schema.namespace,
            schemaRevision: schema.revision,
            symbolTableHash: schema.symbolTable.symbolTableHash,
            resource: resource.identity.id,
            kind: resource.kind,
            fieldCount: listable.count,
            richMetadataCount: min(richMetadataLimit, listed.count),
            collections: collections,
            fields: fields,
            capabilities: capabilities,
            presentationContext: presentationContext,
            indexTruncated: indexTruncated
        )
    }

    /// §6.7: inspection returns §6.4 metadata plus §6.5 observations for the
    /// named addresses only, and never exposes the resource beyond samples.
    static func inspect(
        addresses: [Address],
        schema: RMATPSchema,
        resource: StoredResource
    ) -> (entries: [RMATPManifest.FieldEntry], errors: [RMATPError]) {
        var entries: [RMATPManifest.FieldEntry] = []
        var errors: [RMATPError] = []

        for address in addresses {
            guard let symbol = schema.symbolTable.symbols[address] else {
                errors.append(.unknownAddress(requested: address, namespace: schema.namespace, nearby: []))
                continue
            }
            guard !symbol.schema.sensitive else {
                // A sensitive field must not be describable either.
                errors.append(.unknownAddress(requested: address, namespace: schema.namespace, nearby: []))
                continue
            }
            entries.append(entry(for: symbol,
                                 schema: schema,
                                 observation: resource.observation.summaries[address],
                                 rich: true))
        }
        return (entries, errors)
    }

    /// §6.8: deterministic name search, documented as substring-or-token-prefix
    /// matching over the field name and canonical path. No model inference is
    /// involved, and blind page navigation is never the discovery mechanism.
    static func search(
        query: String,
        withinCollection: Address?,
        limit: Int,
        schema: RMATPSchema,
        resource: StoredResource
    ) -> [RMATPManifest.FieldEntry] {
        let needle = query.lowercased()
        guard !needle.isEmpty else { return [] }

        let candidates = schema.symbolTable.orderedSymbols.filter { symbol in
            guard !symbol.schema.sensitive, !symbol.hidden, !symbol.isCollection else { return false }
            if let withinCollection, symbol.parentCollection != withinCollection { return false }
            return true
        }

        struct Scored {
            let symbol: FieldSymbol
            let score: Int
        }

        let scored: [Scored] = candidates.compactMap { symbol in
            let name = symbol.displayName.lowercased()
            let path = symbol.canonicalPath.description.lowercased()
            if name == needle { return Scored(symbol: symbol, score: 0) }
            if name.hasPrefix(needle) { return Scored(symbol: symbol, score: 1) }
            if name.contains(needle) { return Scored(symbol: symbol, score: 2) }
            // Token prefix: "temp" matches "apparentTemperature" via the
            // camel-case and separator boundaries.
            if tokens(of: symbol.displayName).contains(where: { $0.hasPrefix(needle) }) {
                return Scored(symbol: symbol, score: 3)
            }
            if path.contains(needle) { return Scored(symbol: symbol, score: 4) }
            return nil
        }

        return scored
            .sorted { $0.score == $1.score ? $0.symbol.address < $1.symbol.address : $0.score < $1.score }
            .prefix(min(limit, RMATPBounds.maxSearchResults))
            .map { entry(for: $0.symbol,
                         schema: schema,
                         observation: resource.observation.summaries[$0.symbol.address],
                         rich: true) }
    }

    static func tokens(of name: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for character in name {
            if character == "_" || character == "-" || character == "." {
                if !current.isEmpty { tokens.append(current.lowercased()); current = "" }
                continue
            }
            if character.isUppercase, !current.isEmpty {
                tokens.append(current.lowercased())
                current = String(character)
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { tokens.append(current.lowercased()) }
        return tokens
    }

    private static func entry(
        for symbol: FieldSymbol,
        schema: RMATPSchema,
        observation: FieldObservation?,
        rich: Bool
    ) -> RMATPManifest.FieldEntry {
        RMATPManifest.FieldEntry(
            address: symbol.address,
            path: symbol.canonicalPath.description,
            name: displayName(for: symbol, schema: schema),
            collection: symbol.parentCollection,
            depth: symbol.canonicalPath.segments.count,
            lifecycle: symbol.lifecycle,
            origin: symbol.origin,
            types: symbol.schema.types.map(\.rawValue).sorted(),
            nullable: symbol.schema.nullable,
            shapeUnstable: symbol.schema.shapeUnstable,
            semanticType: symbol.schema.semanticType?.description,
            canonicalUnit: symbol.schema.canonicalUnit?.rawValue,
            description: rich ? symbol.schema.description : nil,
            supportedUnits: rich ? symbol.schema.supportedUnits.map(\.rawValue) : [],
            supportedFormats: rich ? symbol.schema.supportedFormats.map(\.rawValue) : [],
            supportedPredicates: rich ? symbol.schema.supportedPredicates.map(\.rawValue) : [],
            observation: rich ? observation : nil,
            hasRichMetadata: rich
        )
    }

    /// Leaf name, extended with enough of its parent path to stay unambiguous —
    /// two sibling `value` keys under different objects must not both list as
    /// "value".
    private static func displayName(for symbol: FieldSymbol, schema: RMATPSchema) -> String {
        let base = symbol.parentCollection.flatMap { schema.symbolTable.symbols[$0]?.canonicalPath }
            ?? CanonicalPath()
        guard let relative = symbol.canonicalPath.relative(to: base), relative.count > 1 else {
            return symbol.displayName
        }
        return relative.map { segment in
            switch segment {
            case .key(let name), .collection(let name): return name
            case .mapKey: return "$key"
            }
        }.joined(separator: ".")
    }
}

// MARK: - Padding helpers

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }

    func rightPadded(to width: Int) -> String {
        count >= width ? self + " " : self + String(repeating: " ", count: width - count)
    }
}

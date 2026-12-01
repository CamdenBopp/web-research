// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPSymbolTable.swift
//  BrowserKit
//
//  RMATP §5: address allocation, field lifecycle, and cumulative schema
//  evolution — the machinery behind §2.7.
//
//      A stale address MUST either retain its meaning or fail closed.
//      It MUST NEVER silently resolve to a different field.
//
//  Hierarchical addresses (2.3.c) are derived from the current tree, so
//  inserting a field renumbers everything after it and a stale reference
//  silently resolves to a different field. A monotonic per-namespace counter
//  keyed on canonical path gives the required failure mode instead: a stale
//  reference either still means what it meant, or errors.
//

import Foundation

// MARK: - Lifecycle (§5.2)

public enum FieldLifecycle: String, Sendable, Codable, Hashable {
    /// Present in the current resource's observation.
    case active
    /// In the schema, absent from this resource.
    case dormant
    /// Explicitly retired. The address remains reserved forever.
    case retired
}

public enum FieldOrigin: String, Sendable, Codable, Hashable {
    case inferred
    case overlay
}

// MARK: - Field schema

public struct FieldSchema: Sendable, Codable, Hashable {
    /// Widens monotonically; never narrows (§5.3).
    public var types: Set<PrimitiveType> = []
    public var semanticType: SemanticType?
    public var canonicalUnit: Unit?
    public var description: String?
    /// Set when a field is an object in one fetch and a scalar in another.
    public var shapeUnstable: Bool = false
    /// Domain of a low-cardinality string field, accumulated across fetches.
    public var enumDomain: [String]?
    public var enumMeanings: [String: String]?
    /// Overlay-declared narrowing of the advertised sets (§14.2).
    public var unitOverride: [Unit]?
    public var formatOverride: [FormatToken]?
    /// Excluded from samples, observations, and error payloads (§16).
    public var sensitive: Bool = false

    public var nullable: Bool { types.contains(.null) }

    var supportedUnits: [Unit] {
        if let unitOverride { return unitOverride }
        guard let semanticType else { return [] }
        var units = semanticType.defaultUnits
        // A field's canonical unit is always convertible to itself, even when
        // an overlay declares a unit outside the semantic type's default set.
        if let canonicalUnit, !units.contains(canonicalUnit) { units.insert(canonicalUnit, at: 0) }
        return units
    }

    var supportedFormats: [FormatToken] {
        if let formatOverride { return formatOverride }
        guard let semanticType else { return SemanticType.formats(forPrimitives: types) }
        return semanticType.defaultFormats
    }

    var supportedPredicates: [PredicateOperation] {
        guard let semanticType else { return SemanticType.predicates(forPrimitives: types) }
        return semanticType.defaultPredicates
    }

    /// §5.3: a newly observed type is added; a previously observed type is
    /// never removed by absence. Returns true when the merge gained
    /// information, which is what §5.4 keys `schemaRevision` off.
    mutating func merge(observedTypes: Set<PrimitiveType>) -> Bool {
        let widened = observedTypes.subtracting(types)
        guard !widened.isEmpty else { return false }
        types.formUnion(widened)

        let structural: Set<PrimitiveType> = [.object, .array]
        let scalars: Set<PrimitiveType> = [.boolean, .number, .string]
        if !types.isDisjoint(with: structural), !types.isDisjoint(with: scalars) {
            shapeUnstable = true
        }
        return true
    }

    mutating func mergeEnumDomain(_ values: [String], limit: Int) -> Bool {
        guard !values.isEmpty else { return false }
        var domain = enumDomain ?? []
        var changed = false
        for value in values where !domain.contains(value) {
            guard domain.count < limit else {
                // Domain outgrew the advertised cap — it is no longer an enum.
                if enumDomain != nil { enumDomain = nil; changed = true }
                return changed
            }
            domain.append(value)
            changed = true
        }
        if changed { enumDomain = domain }
        return changed
    }
}

// MARK: - Field symbol

public struct FieldSymbol: Sendable, Codable, Hashable {
    /// Never reused within a namespace.
    public let address: Address
    public let canonicalPath: CanonicalPath
    /// The nearest enclosing collection, or nil for root-scoped fields.
    public let parentCollection: Address?
    /// Set when this symbol is itself a collection.
    public var isCollection: Bool
    public var schema: FieldSchema
    public var lifecycle: FieldLifecycle
    public var origin: FieldOrigin
    /// Drives the optional retirement policy of §5.2.
    public var consecutiveAbsences: Int = 0
    /// Overlay `visibility` — advisory to the listing only (§14.4).
    public var hidden: Bool = false
    public var collapsed: Bool = false
    /// Row-local derivation an overlay attached to a synthetic field (§14.5).
    public var syntheticDerivation: SyntheticDerivation?

    public var displayName: String { canonicalPath.displayName }
}

/// A row-local computation an overlay declares as a field, so provider-specific
/// preprocessing lives in the runtime instead of the model's request.
public struct SyntheticDerivation: Sendable, Codable, Hashable {
    public var operation: DerivedOperation
    /// Operands are canonical paths, resolved to addresses at merge time.
    public var operands: [CanonicalPath]
    public var literal: Double?
}

// MARK: - Symbol table (§5.1)

public struct SymbolTable: Sendable, Codable {
    public let namespace: NamespaceID
    public private(set) var nextAddress: Address = 1
    public private(set) var byPath: [CanonicalPath: Address] = [:]
    public private(set) var symbols: [Address: FieldSymbol] = [:]
    /// §5.6. Exhaustion must fail loudly: a silently unallocated field is
    /// invisible to the model in exactly the way §2.7 forbids.
    public var symbolBudget: Int = 4096

    public init(namespace: NamespaceID) {
        self.namespace = namespace
    }

    /// Allocation is keyed by canonical path. The first time a path is seen in
    /// a namespace it receives the next address; thereafter it keeps it.
    public mutating func resolveOrAllocate(
        _ path: CanonicalPath,
        parentCollection: Address?,
        isCollection: Bool,
        origin: FieldOrigin = .inferred
    ) throws -> Address {
        if let existing = byPath[path] { return existing }
        guard symbols.count < symbolBudget else {
            throw RMATPError.symbolBudgetExceeded(namespace: namespace, budget: symbolBudget)
        }

        let address = nextAddress
        nextAddress += 1
        byPath[path] = address
        symbols[address] = FieldSymbol(
            address: address,
            canonicalPath: path,
            parentCollection: parentCollection,
            isCollection: isCollection,
            schema: FieldSchema(),
            lifecycle: .active,
            origin: origin
        )
        return address
    }

    /// Throws rather than returning a neighbour. This is the single most
    /// important line in the implementation.
    public func symbol(at address: Address) throws -> FieldSymbol {
        guard let symbol = symbols[address] else {
            throw RMATPError.unknownAddress(requested: address, namespace: namespace, nearby: [])
        }
        return symbol
    }

    public func address(for path: CanonicalPath) -> Address? { byPath[path] }

    public func contains(_ address: Address) -> Bool { symbols[address] != nil }

    mutating func update(_ address: Address, _ transform: (inout FieldSymbol) -> Void) {
        guard var symbol = symbols[address] else { return }
        transform(&symbol)
        symbols[address] = symbol
    }

    /// Fields belonging to a collection, in allocation order — which is also
    /// document order for the fetch that first revealed them.
    func fields(in collection: Address?) -> [FieldSymbol] {
        symbols.values
            .filter { $0.parentCollection == collection && !$0.isCollection }
            .sorted { $0.address < $1.address }
    }

    var collections: [FieldSymbol] {
        symbols.values.filter(\.isCollection).sorted { $0.address < $1.address }
    }

    var orderedSymbols: [FieldSymbol] {
        symbols.values.sorted { $0.address < $1.address }
    }

    /// §4.2: covers address → canonical path bindings only, so it changes when
    /// a new address is allocated and not when a value changes.
    var symbolTableHash: String {
        let parts = orderedSymbols.map { "\($0.address)=\($0.canonicalPath.description)" }
        return StableHash.digest(parts)
    }
}

// MARK: - Schema (§5.3, §5.4)

/// The accumulated field definitions for a namespace. Inferring a schema
/// independently from each payload makes it flap: one null observation does not
/// prove a field is null-typed, and if schema identity depended on that, the
/// manifest cache would miss constantly *and* describe the field wrongly.
public struct RMATPSchema: Sendable {
    public let namespace: NamespaceID
    public private(set) var revision: Int = 0
    public var symbolTable: SymbolTable
    public private(set) var primaryCollection: Address?
    /// Version of the overlay folded into this schema, if any (§5.4).
    public private(set) var overlayVersion: Int?
    public private(set) var overlayID: OverlayID?

    /// Consecutive-absence count after which a dormant field is retired.
    /// §19 leaves the policy open; never retiring automatically is the safe
    /// default, since retirement is irreversible for the model's purposes.
    public var automaticRetirementThreshold: Int?

    public init(namespace: NamespaceID) {
        self.namespace = namespace
        self.symbolTable = SymbolTable(namespace: namespace)
    }

    /// What a merge did, for logging and for the runtime's cache decision.
    public struct MergeResult: Sendable, Equatable {
        public var schemaStatus: String = "compatible"
        public var schemaRevision: Int = 0
        public var newAddresses: [Address] = []
        public var widenedTypes: [Address] = []
        public var currentlyAbsentAddresses: [Address] = []
        public var retiredAddresses: [Address] = []
        public var manifestReused: Bool = false

        var jsonValue: RMATPValue {
            var object = RMATPObject()
            object["schemaStatus"] = .string(schemaStatus)
            object["schemaRevision"] = .integer(Int64(schemaRevision))
            object["newAddresses"] = .array(newAddresses.map { .integer(Int64($0)) })
            object["widenedTypes"] = .array(widenedTypes.map { .integer(Int64($0)) })
            object["currentlyAbsentAddresses"] = .array(currentlyAbsentAddresses.map { .integer(Int64($0)) })
            object["manifestReused"] = .bool(manifestReused)
            return .object(object)
        }
    }

    /// Folds one resource's inference into the cumulative schema.
    /// `schemaRevision` increments if and only if the schema gains information:
    /// a new path, a widened type set, a new collection, a lifecycle change, or
    /// a new overlay version. Never because values changed, because an optional
    /// field was absent, or because key order differed.
    mutating func merge(_ inference: InferenceResult) throws -> MergeResult {
        var result = MergeResult()
        var gainedInformation = false

        for draft in inference.fields {
            let existed = symbolTable.address(for: draft.path) != nil
            // Inference emits paths in document order, so a collection is
            // always allocated before the fields inside it and this lookup
            // resolves.
            let parent = draft.parentCollectionPath.flatMap { symbolTable.address(for: $0) }
            let address = try symbolTable.resolveOrAllocate(
                draft.path,
                parentCollection: parent,
                isCollection: draft.isCollection
            )

            if !existed {
                result.newAddresses.append(address)
                gainedInformation = true
            }

            symbolTable.update(address) { symbol in
                if symbol.schema.merge(observedTypes: draft.types) {
                    result.widenedTypes.append(address)
                    gainedInformation = true
                }
                if symbol.schema.semanticType == nil, let inferred = draft.semanticType,
                   symbol.origin == .inferred {
                    symbol.schema.semanticType = inferred
                    symbol.schema.canonicalUnit = symbol.schema.canonicalUnit ?? inferred.defaultCanonicalUnit
                    gainedInformation = true
                }
                if let domain = draft.enumDomain,
                   symbol.schema.mergeEnumDomain(domain, limit: RMATPBounds.maxEnumDomainSize) {
                    gainedInformation = true
                }
                if symbol.lifecycle == .dormant {
                    symbol.lifecycle = .active
                    gainedInformation = true
                }
                symbol.consecutiveAbsences = 0
            }
        }

        // Fields in the schema but absent from this resource go dormant. An
        // absent field is NOT retired automatically — optional fields are
        // routinely absent, and retirement is forever.
        let present = Set(inference.fields.compactMap { symbolTable.address(for: $0.path) })
        for symbol in symbolTable.orderedSymbols where symbol.origin == .inferred {
            guard !present.contains(symbol.address) else { continue }
            guard symbol.lifecycle != .retired else { continue }

            result.currentlyAbsentAddresses.append(symbol.address)
            symbolTable.update(symbol.address) { field in
                if field.lifecycle == .active {
                    field.lifecycle = .dormant
                    gainedInformation = true
                }
                field.consecutiveAbsences += 1

                if let threshold = automaticRetirementThreshold, field.consecutiveAbsences >= threshold {
                    field.lifecycle = .retired
                    result.retiredAddresses.append(field.address)
                    gainedInformation = true
                }
            }
        }

        if primaryCollection == nil, let primary = inference.primaryCollectionPath,
           let address = symbolTable.address(for: primary) {
            primaryCollection = address
            gainedInformation = true
        }

        if gainedInformation { revision += 1 }
        result.schemaRevision = revision
        result.manifestReused = !gainedInformation
        return result
    }

    /// Applies overlay metadata. Addresses stay owned by the symbol table — an
    /// overlay attaches definitions to canonical paths and MUST NOT allocate,
    /// reassign, or reorder addresses, since doing so would violate §2.7 the
    /// moment an overlay were added, edited, or rolled back.
    mutating func apply(_ overlay: RMATPOverlay) {
        guard overlayID != overlay.id || overlayVersion != overlay.version else { return }
        overlayID = overlay.id
        overlayVersion = overlay.version

        for (pathText, definition) in overlay.fields.sorted(by: { $0.key < $1.key }) {
            guard let path = try? CanonicalPath(parsing: pathText) else { continue }
            guard let address = symbolTable.address(for: path) else { continue }
            symbolTable.update(address) { symbol in definition.apply(to: &symbol) }
        }

        for synthetic in overlay.syntheticFields {
            guard let path = try? CanonicalPath(parsing: synthetic.path) else { continue }
            let parent = synthetic.collectionPath
                .flatMap { try? CanonicalPath(parsing: $0) }
                .flatMap { symbolTable.address(for: $0) }
            guard let address = try? symbolTable.resolveOrAllocate(
                path,
                parentCollection: parent,
                isCollection: false,
                origin: .overlay
            ) else { continue }

            symbolTable.update(address) { symbol in
                symbol.schema.semanticType = synthetic.semanticType
                symbol.schema.canonicalUnit = synthetic.canonicalUnit ?? synthetic.semanticType?.defaultCanonicalUnit
                symbol.schema.description = synthetic.description
                symbol.schema.types = synthetic.types
                symbol.syntheticDerivation = synthetic.derivation
                symbol.lifecycle = .active
            }
        }

        if let primaryPath = overlay.primaryCollection,
           let path = try? CanonicalPath(parsing: primaryPath),
           let address = symbolTable.address(for: path) {
            primaryCollection = address
        }

        revision += 1
    }

    /// §5.7: prior revisions stay meaningful because addresses never rebind.
    func isKnownRevision(_ candidate: Int) -> Bool {
        candidate >= 0 && candidate <= revision
    }
}

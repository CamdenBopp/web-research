// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPRuntime.swift
//  BrowserKit
//
//  The RMATP-Core-1 runtime (§17.1): holds the persisted symbol tables and
//  cumulative schemas, ingests resources, serves manifests, and executes
//  projections.
//
//  The cache rule of §4.2 is the whole point of the identity split: manifest
//  regeneration is triggered by `schemaRevision` alone, never by content or
//  shape hashes changing. A weather payload changes hourly and its schema
//  changes every few years, so the second and subsequent fetches in a session
//  skip the inspection pass entirely.
//

import Foundation

// MARK: - Stored resource

/// One ingested payload plus what it revealed. Kept separate from the schema so
/// a cached manifest can be reused with fresh observations attached (§6.5).
struct StoredResource: Sendable {
    let identity: ResourceIdentity
    let value: RMATPValue
    let kind: String
    let observation: RMATPObservationSet
    let ingestedAt: Date
}

// MARK: - Runtime

public actor RMATPRuntime {

    /// Shared instance so symbol tables and schemas survive across turns —
    /// which is what makes a stale address from an earlier turn still resolve.
    public static let shared = RMATPRuntime()

    private var schemas: [NamespaceID: RMATPSchema] = [:]
    private var resources: [ResourceID: StoredResource] = [:]
    /// Manifests keyed by (namespace, revision, resource): the schema part is
    /// reused across resources, the observations are not.
    private var manifestCache: [String: RMATPManifest] = [:]
    private var resourceOrder: [ResourceID] = []

    private let capabilities: RMATPCapabilities
    private var overlayRegistry: RMATPOverlayRegistry
    private let maxRetainedResources: Int

    public init(
        capabilities: RMATPCapabilities = .core,
        overlays: RMATPOverlayRegistry = RMATPOverlayRegistry(),
        maxRetainedResources: Int = 24
    ) {
        self.capabilities = capabilities
        self.overlayRegistry = overlays
        self.maxRetainedResources = maxRetainedResources
    }

    public func register(overlay: RMATPOverlay) {
        overlayRegistry.register(overlay)
    }

    // MARK: - Ingestion

    public struct IngestResult: Sendable {
        public let namespace: NamespaceID
        public let resource: ResourceID
        public let schemaRevision: Int
        public let manifest: RMATPManifest
        public let merge: RMATPSchema.MergeResult
        /// True when the cached manifest was reused — no schema change, so no
        /// inspection pass is needed.
        public var manifestReused: Bool { merge.manifestReused }
    }

    /// Decodes, infers, merges, and returns the manifest for one payload.
    public func ingest(
        data: Data,
        kind: RMATPResourceKind,
        bindingKey: BindingKey,
        sourceURL: URL? = nil,
        presentationContext: PresentationContext,
        fetchedAt: Date
    ) throws -> IngestResult {
        let value = try RMATPResourceDecoder.decode(data: data, kind: kind)
        return try ingest(
            value: value,
            kind: kind.rawValue,
            contentHash: StableHash.digest([kind.rawValue, String(data.count), String(StableHash.fnv1a(String(decoding: data.prefix(65_536), as: UTF8.self)))]),
            bindingKey: bindingKey,
            sourceURL: sourceURL,
            presentationContext: presentationContext,
            fetchedAt: fetchedAt
        )
    }

    /// Ingests an already-decoded value. Host adapters (SQL result sets,
    /// decoded binary structures) enter here.
    public func ingest(
        value: RMATPValue,
        kind: String,
        contentHash: String,
        bindingKey: BindingKey,
        sourceURL: URL? = nil,
        presentationContext: PresentationContext,
        fetchedAt: Date
    ) throws -> IngestResult {
        // An overlay may declare the binding key, which takes precedence over
        // the default path-pattern derivation (§14.3).
        let effectiveKey = overlayRegistry.normalizedBindingKey(for: bindingKey)
        let namespace = effectiveKey.namespaceID
        var schema = schemas[namespace] ?? RMATPSchema(namespace: namespace)

        // Allocation happens inside the merge, against the persisted table, so
        // a path keeps the address it was first given — in this process or a
        // previous one.
        let resolved = RMATPInference.infer(value)
        let merge = try schema.merge(resolved)
        if let overlay = overlayRegistry.overlay(for: effectiveKey),
           schema.overlayVersionApplied != overlay.version || schema.overlayIDApplied != overlay.id {
            schema.apply(overlay)
        }
        schemas[namespace] = schema

        let identity = ResourceIdentity(
            namespace: namespace,
            contentHash: contentHash,
            fetchedAt: fetchedAt,
            sourceURL: sourceURL
        )

        var summaries: [Address: FieldObservation] = [:]
        var rowCounts: [Address: Int] = [:]
        var present: Set<Address> = []
        for (path, observation) in resolved.observations {
            guard let address = schema.symbolTable.address(for: path) else { continue }
            summaries[address] = observation
            present.insert(address)
        }
        for (path, count) in resolved.collectionRowCounts {
            guard let address = schema.symbolTable.address(for: path) else { continue }
            rowCounts[address] = count
            present.insert(address)
        }

        let stored = StoredResource(
            identity: identity,
            value: value,
            kind: kind,
            observation: RMATPObservationSet(
                resource: identity.id,
                presentAddresses: present,
                summaries: summaries,
                collectionRowCounts: rowCounts,
                shapeHash: resolved.shapeHash
            ),
            ingestedAt: fetchedAt
        )
        store(stored)

        let manifest = RMATPManifestBuilder.build(
            schema: schema,
            resource: stored,
            capabilities: capabilities,
            presentationContext: presentationContext
        )
        manifestCache[manifestKey(namespace: namespace, revision: schema.revision, resource: identity.id)] = manifest

        return IngestResult(
            namespace: namespace,
            resource: identity.id,
            schemaRevision: schema.revision,
            manifest: manifest,
            merge: merge
        )
    }

    // MARK: - Manifest access

    public func manifest(for resource: ResourceID, presentationContext: PresentationContext) throws -> RMATPManifest {
        let stored = try storedResource(resource)
        let schema = try schema(for: stored.identity.namespace)
        let key = manifestKey(namespace: schema.namespace, revision: schema.revision, resource: resource)
        if let cached = manifestCache[key] { return cached }

        let manifest = RMATPManifestBuilder.build(
            schema: schema,
            resource: stored,
            capabilities: capabilities,
            presentationContext: presentationContext
        )
        manifestCache[key] = manifest
        return manifest
    }

    /// §6.7
    public func inspect(addresses: [Address], resource: ResourceID) throws
        -> (entries: [RMATPManifest.FieldEntry], errors: [RMATPError]) {
        let stored = try storedResource(resource)
        let schema = try schema(for: stored.identity.namespace)
        return RMATPManifestBuilder.inspect(addresses: addresses, schema: schema, resource: stored)
    }

    /// §6.8
    public func searchFields(
        query: String,
        withinCollection: Address?,
        limit: Int,
        resource: ResourceID
    ) throws -> [RMATPManifest.FieldEntry] {
        let stored = try storedResource(resource)
        let schema = try schema(for: stored.identity.namespace)
        return RMATPManifestBuilder.search(
            query: query,
            withinCollection: withinCollection,
            limit: limit,
            schema: schema,
            resource: stored
        )
    }

    // MARK: - Projection

    public func project(_ request: ProjectionRequest) throws -> ProjectionResult {
        let stored = try storedResource(request.resource)
        let schema = try schema(for: stored.identity.namespace)
        let executor = RMATPExecutor(schema: schema, resource: stored, capabilities: capabilities)
        return try executor.execute(request)
    }

    // MARK: - Introspection (tests, tooling, host apps)

    public func schemaRevision(for namespace: NamespaceID) -> Int? {
        schemas[namespace]?.revision
    }

    public func address(for path: String, in namespace: NamespaceID) -> Address? {
        guard let schema = schemas[namespace], let canonical = try? CanonicalPath(parsing: path) else { return nil }
        return schema.symbolTable.address(for: canonical)
    }

    public func canonicalPath(for address: Address, in namespace: NamespaceID) -> String? {
        schemas[namespace]?.symbolTable.symbols[address]?.canonicalPath.description
    }

    public func lifecycle(of address: Address, in namespace: NamespaceID) -> FieldLifecycle? {
        schemas[namespace]?.symbolTable.symbols[address]?.lifecycle
    }

    public func knownResources() -> [ResourceID] { resourceOrder }

    func symbolTable(for namespace: NamespaceID) -> SymbolTable? {
        schemas[namespace]?.symbolTable
    }

    public func resourceNamespace(_ resource: ResourceID) -> NamespaceID? {
        resources[resource]?.identity.namespace
    }

    public func primaryCollection(of resource: ResourceID) -> Address? {
        guard let stored = resources[resource] else { return nil }
        return schemas[stored.identity.namespace]?.primaryCollection
    }

    /// Retires a field by policy or overlay decision (§5.2). The address is
    /// never freed.
    public func retire(address: Address, in namespace: NamespaceID) {
        guard var schema = schemas[namespace] else { return }
        schema.symbolTable.update(address) { $0.lifecycle = .retired }
        schemas[namespace] = schema
    }

    // MARK: - Internals

    private func storedResource(_ id: ResourceID) throws -> StoredResource {
        guard let stored = resources[id] else {
            throw RMATPValidationFailure(errors: [.unknownResource(id: id.rawValue)])
        }
        return stored
    }

    private func schema(for namespace: NamespaceID) throws -> RMATPSchema {
        guard let schema = schemas[namespace] else {
            throw RMATPValidationFailure(errors: [
                .schemaRevisionUnknown(namespace: namespace.rawValue, revision: nil, currentRevision: nil)
            ])
        }
        return schema
    }

    private func manifestKey(namespace: NamespaceID, revision: Int, resource: ResourceID) -> String {
        "\(namespace.rawValue)#\(revision)#\(resource.rawValue)"
    }

    /// Payloads are evicted oldest-first; schemas and symbol tables are not,
    /// since an address must keep resolving long after its resource is gone.
    private func store(_ resource: StoredResource) {
        if resources[resource.identity.id] == nil {
            resourceOrder.append(resource.identity.id)
        }
        resources[resource.identity.id] = resource

        while resourceOrder.count > maxRetainedResources {
            let oldest = resourceOrder.removeFirst()
            resources[oldest] = nil
            manifestCache = manifestCache.filter { !$0.key.hasSuffix("#\(oldest.rawValue)") }
        }
    }
}

// MARK: - Resource decoding

public enum RMATPResourceKind: String, Sendable, CaseIterable, Codable {
    case json
    case csv
    case tsv

    /// Content types that decode into an addressable structure. Anything else
    /// stays on the readable-text path — RMATP is for structured resources, and
    /// pretending an HTML article is a table would help nobody.
    public static func detect(mimeType: String, url: URL?, sniff: Data) -> RMATPResourceKind? {
        let type = mimeType.lowercased()
        if type.contains("json") { return .json }
        if type.contains("csv") { return .csv }
        if type.contains("tab-separated") { return .tsv }

        let pathExtension = url?.pathExtension.lowercased()
        if pathExtension == "json" || pathExtension == "geojson" { return .json }
        if pathExtension == "csv" { return .csv }
        if pathExtension == "tsv" { return .tsv }

        // Content sniffing for the very common case of JSON served as
        // text/plain or application/octet-stream.
        if type.isEmpty || type.hasPrefix("text/plain") || type.contains("octet-stream") {
            let prefix = sniff.prefix(512).drop(while: { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 })
            if let first = prefix.first, first == UInt8(ascii: "{") || first == UInt8(ascii: "[") {
                return .json
            }
        }
        return nil
    }
}

enum RMATPResourceDecoder {

    static func decode(data: Data, kind: RMATPResourceKind) throws -> RMATPValue {
        switch kind {
        case .json:
            let value = try RMATPJSON.parse(data)
            // A root-level array has no key to address, so it is wrapped. The
            // synthetic `items` name is documented and stable, which matters
            // because it becomes part of every canonical path in the namespace.
            if case .array = value {
                return .object(RMATPObject([("items", value)]))
            }
            return value
        case .csv:
            return RMATPDelimitedText.parse(String(decoding: data, as: UTF8.self), delimiter: ",")
        case .tsv:
            return RMATPDelimitedText.parse(String(decoding: data, as: UTF8.self), delimiter: "\t")
        }
    }
}

// MARK: - Schema overlay bookkeeping

extension RMATPSchema {
    var overlayVersionApplied: Int? { overlayVersion }
    var overlayIDApplied: OverlayID? { overlayID }
}

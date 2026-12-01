// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPTools.swift
//  BrowserKit
//
//  The model-facing surface: decoding a projection request out of tool-call
//  arguments, and rendering manifests and results back.
//
//  Everything the model emits here is checked against an advertised set before
//  execution (§2.1, §2.6). A format name that does not parse is not coerced or
//  ignored — it becomes an `unsupportedFormat` error carrying the field's
//  supported list, so the repair costs one turn rather than an inspection pass.
//

import Foundation

// MARK: - Decoding

enum RMATPRequestDecoder {

    /// A token the model emitted that is not in the advertised vocabulary. The
    /// runtime fills in the `supported` list from the schema before reporting,
    /// since only it knows what the cited field advertises.
    struct DecodeIssue: Sendable {
        enum Kind: Sendable { case format, unit, predicate, operation, aggregation, selector }
        let kind: Kind
        let raw: String
        let address: Address?
    }

    struct Decoded: Sendable {
        var request: ProjectionRequest
        var issues: [DecodeIssue]
    }

    static func decode(
        arguments: RMATPObject,
        resource: ResourceID,
        defaultContext: PresentationContext
    ) throws -> Decoded {
        var issues: [DecodeIssue] = []

        let context = PresentationContext.decode(
            arguments["presentationContext"],
            defaultEvaluationTime: defaultContext.evaluationTime
        ).merging(defaults: defaultContext, explicit: arguments["presentationContext"]?.asObject)

        var request = ProjectionRequest(resource: resource, presentationContext: context)

        if let namespace = arguments["namespace"]?.asString { request.namespace = NamespaceID(namespace) }
        if let revision = arguments["schemaRevision"]?.asDouble { request.schemaRevision = Int(revision) }
        if let collection = address(from: arguments["collection"]) { request.collection = collection }

        // derive
        if case .array(let entries)? = arguments["derive"] {
            for entry in entries {
                guard let object = entry.asObject, let id = object["id"]?.asString else { continue }
                guard let rawOperation = object["operation"]?.asString else { continue }
                guard let operation = DerivedOperation(rawValue: rawOperation) else {
                    issues.append(.init(kind: .operation, raw: rawOperation, address: nil))
                    continue
                }
                var operands: [FieldRef] = []
                if let left = fieldRef(from: object["left"]) { operands.append(left) }
                if let right = fieldRef(from: object["right"]) { operands.append(right) }
                if case .array(let raw)? = object["operands"] {
                    operands += raw.compactMap { fieldRef(from: $0) }
                }
                if let single = fieldRef(from: object["field"]) { operands.append(single) }

                request.derive.append(DerivedField(
                    id: id,
                    operation: operation,
                    operands: operands,
                    literal: object["literal"] ?? object["value"],
                    component: object["component"]?.asString
                ))
            }
        }

        // filter
        if let filter = arguments["filter"] {
            request.filter = predicate(from: filter, issues: &issues)
        }

        // sort
        if case .array(let keys)? = arguments["sort"] {
            for key in keys {
                if let ref = fieldRef(from: key) {
                    request.sort.append(SortKey(field: ref))
                    continue
                }
                guard let object = key.asObject, let ref = fieldRef(from: object["field"]) else { continue }
                let direction = object["direction"]?.asString == "descending" ? SortDirection.descending : .ascending
                let nulls = object["nulls"]?.asString.flatMap(NullOrdering.init(rawValue:))
                request.sort.append(SortKey(field: ref, direction: direction, nullOrdering: nulls))
            }
        }

        // window / row selectors — mutually exclusive (§10.6)
        if let window = arguments["window"]?.asObject {
            if let count = window["count"]?.asDouble {
                request.selector = .offsetCount(offset: Int(window["offset"]?.asDouble ?? 0), count: Int(count))
            } else if let first = window["first"]?.asDouble {
                request.selector = .first(Int(first))
            } else if let last = window["last"]?.asDouble {
                request.selector = .last(Int(last))
            } else if let from = window["from"]?.asDouble, let through = window["through"]?.asDouble {
                request.selector = .range(from: Int(from), through: Int(through))
            }
        } else if let first = arguments["first"]?.asDouble {
            request.selector = .first(Int(first))
        } else if let last = arguments["last"]?.asDouble {
            request.selector = .last(Int(last))
        }

        // fields — RMATPObject preserves key order, so output column order is
        // the model's choice and is reproducible.
        if let fields = arguments["fields"]?.asObject {
            for (alias, spec) in fields.entries {
                guard let selection = fieldSelection(from: spec, issues: &issues) else { continue }
                request.fields.append((alias, selection))
            }
        }

        // aggregate
        if let aggregate = arguments["aggregate"]?.asObject {
            let scope = aggregate["scope"]?.asString.flatMap(AggregateScope.init(rawValue:)) ?? .filtered
            var values: [(alias: String, spec: AggregateSpec)] = []
            if let specs = aggregate["values"]?.asObject {
                for (alias, raw) in specs.entries {
                    guard let object = raw.asObject,
                          let rawOperation = object["operation"]?.asString else { continue }
                    guard let operation = AggregationOperation(rawValue: rawOperation) else {
                        issues.append(.init(kind: .aggregation, raw: rawOperation, address: nil))
                        continue
                    }
                    let field = fieldRef(from: object["field"])
                    var unit: Unit?
                    if let rawUnit = object["unit"]?.asString {
                        unit = Unit(rawValue: rawUnit)
                        if unit == nil {
                            issues.append(.init(kind: .unit, raw: rawUnit, address: field.flatMap(addressOf)))
                        }
                    }
                    var format: FormatToken?
                    if let rawFormat = object["format"]?.asString {
                        format = FormatToken(rawValue: rawFormat)
                        if format == nil {
                            issues.append(.init(kind: .format, raw: rawFormat, address: field.flatMap(addressOf)))
                        }
                    }
                    values.append((alias, AggregateSpec(operation: operation, field: field, unit: unit, format: format)))
                }
            }
            if !values.isEmpty {
                request.aggregate = AggregateSection(scope: scope, values: values)
            }
        }

        return Decoded(request: request, issues: issues)
    }

    // MARK: Pieces

    private static func fieldSelection(from value: RMATPValue, issues: inout [DecodeIssue]) -> FieldSelection? {
        // Shorthand: `"temperature": 21`. Accepted because it costs a small
        // model far less than the full object form, and means the same thing.
        if let address = address(from: value) {
            return FieldSelection(source: .address(address))
        }
        if let derived = value.asString {
            return FieldSelection(source: .derived(derived))
        }
        guard let object = value.asObject else { return nil }

        let source: FieldSelection.Source
        if let address = address(from: object["address"]) {
            source = .address(address)
        } else if let derived = object["derived"]?.asString {
            source = .derived(derived)
        } else {
            return nil
        }

        let addressForIssues: Address? = {
            if case .address(let address) = source { return address }
            return nil
        }()

        var unit: Unit?
        if let rawUnit = object["unit"]?.asString {
            unit = Unit(rawValue: rawUnit)
            if unit == nil { issues.append(.init(kind: .unit, raw: rawUnit, address: addressForIssues)) }
        }

        var format: FormatToken?
        if let rawFormat = object["format"]?.asString {
            format = FormatToken(rawValue: rawFormat)
            if format == nil { issues.append(.init(kind: .format, raw: rawFormat, address: addressForIssues)) }
        }

        var rendering: FieldSelection.Rendering?
        if let raw = object["rendering"]?.asObject {
            var visual: FormatToken?
            var spoken: FormatToken?
            if let rawVisual = raw["visual"]?.asString {
                visual = FormatToken(rawValue: rawVisual)
                if visual == nil { issues.append(.init(kind: .format, raw: rawVisual, address: addressForIssues)) }
            }
            if let rawSpoken = raw["spoken"]?.asString {
                spoken = FormatToken(rawValue: rawSpoken)
                if spoken == nil { issues.append(.init(kind: .format, raw: rawSpoken, address: addressForIssues)) }
            }
            rendering = .init(visual: visual, spoken: spoken)
        }

        let onUnavailable = object["onUnavailable"]?.asString == "null"
            ? FieldSelection.OnUnavailable.null
            : .error

        return FieldSelection(source: source, unit: unit, format: format,
                              rendering: rendering, onUnavailable: onUnavailable)
    }

    private static func predicate(from value: RMATPValue, issues: inout [DecodeIssue]) -> PredicateNode? {
        guard let object = value.asObject else { return nil }

        if case .array(let children)? = object["all"] {
            return .all(children.compactMap { predicate(from: $0, issues: &issues) })
        }
        if case .array(let children)? = object["any"] {
            return .any(children.compactMap { predicate(from: $0, issues: &issues) })
        }
        if let child = object["not"], let node = predicate(from: child, issues: &issues) {
            return .not(node)
        }

        guard let rawOperation = object["operation"]?.asString else { return nil }
        guard let operation = PredicateOperation(rawValue: rawOperation) else {
            issues.append(.init(kind: .predicate, raw: rawOperation, address: address(from: object["field"])))
            return nil
        }
        guard let field = fieldRef(from: object["field"]) else { return nil }
        return .leaf(operation: operation, field: field, value: object["value"] ?? object["values"])
    }

    private static func fieldRef(from value: RMATPValue?) -> FieldRef? {
        guard let value else { return nil }
        if let address = address(from: value) { return .address(address) }
        if let text = value.asString { return .derived(text) }
        if let object = value.asObject {
            if let address = address(from: object["address"]) { return .address(address) }
            if let derived = object["derived"]?.asString { return .derived(derived) }
        }
        return nil
    }

    private static func address(from value: RMATPValue?) -> Address? {
        guard let value else { return nil }
        switch value {
        case .integer(let integer) where integer > 0: return Address(integer)
        case .double(let double) where double > 0 && double == double.rounded(): return Address(double)
        // Some models emit addresses as strings; accepting the digits is not
        // the same as accepting an invented token, so it is safe.
        case .string(let text): return UInt64(text)
        default: return nil
        }
    }

    private static func addressOf(_ ref: FieldRef) -> Address? {
        if case .address(let address) = ref { return address }
        return nil
    }
}

private extension PresentationContext {
    /// Caller defaults win for anything the model did not explicitly set, so a
    /// tool call that omits locale still gets the host's locale rather than a
    /// hardcoded one — and the effective context is echoed either way (§8.1).
    func merging(defaults: PresentationContext, explicit: RMATPObject?) -> PresentationContext {
        var merged = self
        if explicit?["locale"] == nil { merged.locale = defaults.locale }
        if explicit?["timeZone"] == nil { merged.timeZone = defaults.timeZone }
        if explicit?["calendar"] == nil { merged.calendar = defaults.calendar }
        if explicit?["unitSystem"] == nil { merged.unitSystem = defaults.unitSystem }
        return merged
    }
}

// MARK: - Runtime tool entry points

extension RMATPRuntime {

    /// Executes a decoded tool call, converting decode issues into corrective
    /// payloads that name the field's advertised alternatives.
    public func projectFromToolArguments(
        _ arguments: RMATPObject,
        resource: ResourceID,
        defaultContext: PresentationContext
    ) throws -> ProjectionResult {
        let decoded = try RMATPRequestDecoder.decode(
            arguments: arguments,
            resource: resource,
            defaultContext: defaultContext
        )

        if !decoded.issues.isEmpty {
            throw RMATPValidationFailure(errors: decoded.issues.map { issue in
                let supported = advertised(for: issue, resource: resource)
                switch issue.kind {
                case .format:
                    return .unsupportedFormat(requested: issue.raw, address: issue.address, supported: supported)
                case .unit:
                    return .unsupportedUnit(requested: issue.raw, address: issue.address, supported: supported)
                case .predicate:
                    return .unsupportedPredicate(operation: issue.raw, address: issue.address, supported: supported)
                case .selector:
                    return .unsupportedSelector(form: issue.raw, supported: supported)
                case .operation, .aggregation:
                    return .unsupportedOperation(operation: issue.raw, supported: supported)
                }
            })
        }

        return try project(decoded.request)
    }

    private func advertised(for issue: RMATPRequestDecoder.DecodeIssue, resource: ResourceID) -> [String] {
        let symbol = issue.address.flatMap { address -> FieldSymbol? in
            guard let namespace = resourceNamespace(resource) else { return nil }
            return self.symbol(at: address, in: namespace)
        }

        switch issue.kind {
        case .format:
            return (symbol?.schema.supportedFormats ?? FormatToken.allCases).map(\.rawValue)
        case .unit:
            return (symbol?.schema.supportedUnits ?? []).map(\.rawValue)
        case .predicate:
            return (symbol?.schema.supportedPredicates ?? PredicateOperation.allCases).map(\.rawValue)
        case .selector:
            return RowSelectorForm.allCases.map(\.rawValue)
        case .operation:
            return DerivedOperation.allCases.map(\.rawValue)
        case .aggregation:
            return AggregationOperation.allCases.map(\.rawValue)
        }
    }

    func symbol(at address: Address, in namespace: NamespaceID) -> FieldSymbol? {
        symbolTable(for: namespace)?.symbols[address]
    }
}

// MARK: - Rendering for the model

enum RMATPToolRendering {

    /// The manifest as the model sees it: the complete field index plus a short
    /// statement of how to ask for data. The payload itself never appears.
    static func manifestMessage(_ manifest: RMATPManifest, sourceURL: URL?) -> String {
        var parts: [String] = []
        if let sourceURL {
            parts.append("Structured resource: \(sourceURL.absoluteString)")
        }
        parts.append(manifest.listing())
        parts.append("""
        Read this data with project_data — do not ask to fetch the raw payload.
        resource = "\(manifest.resource.rawValue)"\(manifest.collections.first(where: \.primary).map { ", primary collection = \($0.address)" } ?? "")
        Cite fields by the integer address shown at the left of each line.
        inspect_fields gives full metadata and value distributions for specific addresses; \
        search_fields finds fields by name.
        """)
        return parts.joined(separator: "\n\n")
    }

    static func resultMessage(_ result: ProjectionResult) -> String {
        var text = RMATPJSON.encode(result.jsonValue, pretty: true)
        if result.meta.matchedRows > result.meta.returnedRows {
            text += "\n\n(Showing \(result.meta.returnedRows) of \(result.meta.matchedRows) matching rows. "
            text += "Window further with \"window\": {\"offset\": \(result.meta.returnedRows), \"count\": …}.)"
        }
        return text
    }

    static func inspectionMessage(entries: [RMATPManifest.FieldEntry], errors: [RMATPError]) -> String {
        var object = RMATPObject()
        object["fields"] = .array(entries.map(\.metadataJSON))
        if !errors.isEmpty {
            object["errors"] = .array(errors.map(\.jsonValue))
        }
        return RMATPJSON.encode(.object(object), pretty: true)
    }

    static func searchMessage(entries: [RMATPManifest.FieldEntry], query: String) -> String {
        guard !entries.isEmpty else {
            return "No fields matched \"\(query)\". Matching is substring and token-prefix over field names and paths."
        }
        var object = RMATPObject()
        object["query"] = .string(query)
        object["matches"] = .array(entries.map { entry in
            .object(RMATPObject([
                ("address", .integer(Int64(entry.address))),
                ("path", .string(entry.path)),
                ("semanticType", entry.semanticType.map { RMATPValue.string($0) } ?? .null),
            ]))
        })
        return RMATPJSON.encode(.object(object), pretty: true)
    }

    static func errorMessage(_ error: Error) -> String {
        if let failure = error as? RMATPValidationFailure {
            return RMATPJSON.encode(failure.jsonValue, pretty: true)
        }
        if let rmatp = error as? RMATPError {
            return RMATPJSON.encode(.object(RMATPObject([("error", rmatp.jsonValue)])), pretty: true)
        }
        return RMATPJSON.encode(.object(RMATPObject([
            ("error", .object(RMATPObject([
                ("code", .string("malformedRequest")),
                ("message", .string(error.localizedDescription)),
            ]))),
        ])), pretty: true)
    }
}

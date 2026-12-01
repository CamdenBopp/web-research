// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPRequest.swift
//  BrowserKit
//
//  RMATP §8 (presentation context) and §10 (the projection request).
//
//  Two decisions here are load-bearing. Locale, time zone, and evaluation time
//  are explicit request parameters rather than ambient process state, because a
//  runtime that reads them from the environment produces different results for
//  identical requests (§2.4). And boolean structure is explicit — implicit
//  AND-of-list is invisible in the request, differs between implementations,
//  and cannot express disjunction.
//

import Foundation

// MARK: - Presentation context (§8)

public struct PresentationContext: Sendable, Hashable {
    public var locale: String
    public var timeZone: String
    public var calendar: String
    public var unitSystem: UnitSystem
    /// §8.2: time-relative predicates are named against this, never the wall
    /// clock, so extraction stays pure and a harness can pin time.
    public var evaluationTime: Date

    public init(
        locale: String = "en-US",
        timeZone: String = "UTC",
        calendar: String = "gregorian",
        unitSystem: UnitSystem = .canonical,
        evaluationTime: Date
    ) {
        self.locale = locale
        self.timeZone = timeZone
        self.calendar = calendar
        self.unitSystem = unitSystem
        self.evaluationTime = evaluationTime
    }

    var resolvedLocale: Locale { Locale(identifier: locale.replacingOccurrences(of: "-", with: "_")) }
    var resolvedTimeZone: TimeZone { TimeZone(identifier: timeZone) ?? TimeZone(identifier: "UTC")! }

    /// The runtime MUST echo the full effective context, including defaults.
    var jsonValue: RMATPValue {
        .object(RMATPObject([
            ("locale", .string(locale)),
            ("timeZone", .string(timeZone)),
            ("calendar", .string(calendar)),
            ("unitSystem", .string(unitSystem.rawValue)),
            ("evaluationTime", .string(RMATPFormatting.iso8601(evaluationTime, timeZone: resolvedTimeZone))),
        ]))
    }

    static func decode(_ value: RMATPValue?, defaultEvaluationTime: Date) -> PresentationContext {
        guard let object = value?.asObject else {
            return PresentationContext(evaluationTime: defaultEvaluationTime)
        }
        let evaluationTime = object["evaluationTime"]?.asString
            .flatMap(RMATPTemporal.parse) ?? defaultEvaluationTime
        return PresentationContext(
            locale: object["locale"]?.asString ?? "en-US",
            timeZone: object["timeZone"]?.asString ?? "UTC",
            calendar: object["calendar"]?.asString ?? "gregorian",
            unitSystem: object["unitSystem"]?.asString.flatMap(UnitSystem.init(rawValue:)) ?? .canonical,
            evaluationTime: evaluationTime
        )
    }
}

// MARK: - Field references (§10.3)

/// Leaf predicates reference source addresses or derived-field ids, never
/// output aliases: aliases come into existence during projection (step 11) and
/// do not exist when predicates run (step 5).
public enum FieldRef: Sendable, Hashable {
    case address(Address)
    case derived(String)

    var describedName: String {
        switch self {
        case .address(let address): return String(address)
        case .derived(let id): return id
        }
    }
}

// MARK: - Predicates

public indirect enum PredicateNode: Sendable, Hashable {
    case all([PredicateNode])
    case any([PredicateNode])
    case not(PredicateNode)
    case leaf(operation: PredicateOperation, field: FieldRef, value: RMATPValue?)
}

// MARK: - Derived fields (§10.4)

/// Row-local in v0.1: computed from other fields of the same row. All
/// derivations happen before filtering and sorting, so a derived value can be
/// filtered on and sorted by. Deriving from an aggregate is §15.2.
public struct DerivedField: Sendable, Hashable {
    public var id: String
    public var operation: DerivedOperation
    public var operands: [FieldRef]
    /// Literal right-hand operand, for `roundTo`/`multiply`-style operations.
    public var literal: RMATPValue?
    /// `dateComponent` selector: year, month, day, hour, minute, weekday.
    public var component: String?

    public init(id: String, operation: DerivedOperation, operands: [FieldRef],
                literal: RMATPValue? = nil, component: String? = nil) {
        self.id = id
        self.operation = operation
        self.operands = operands
        self.literal = literal
        self.component = component
    }
}

// MARK: - Sorting and windows

public struct SortKey: Sendable, Hashable {
    public var field: FieldRef
    public var direction: SortDirection
    public var nullOrdering: NullOrdering?

    public init(field: FieldRef, direction: SortDirection = .ascending, nullOrdering: NullOrdering? = nil) {
        self.field = field
        self.direction = direction
        self.nullOrdering = nullOrdering
    }
}

/// §10.6: where multiple selector forms are advertised they MUST be mutually
/// exclusive within a request.
public enum RowSelector: Sendable, Hashable {
    case offsetCount(offset: Int, count: Int)
    case first(Int)
    case last(Int)
    case range(from: Int, through: Int)

    var form: RowSelectorForm {
        switch self {
        case .offsetCount: return .offsetCount
        case .first: return .first
        case .last: return .last
        case .range: return .range
        }
    }
}

// MARK: - Field selection (§10.2)

public struct FieldSelection: Sendable, Hashable {
    public enum Source: Sendable, Hashable {
        case address(Address)
        case derived(String)
    }

    public var source: Source
    public var unit: Unit?
    public var format: FormatToken?
    public var rendering: Rendering?
    /// §13.1: opt in to null-for-dormant instead of failing the whole request.
    public var onUnavailable: OnUnavailable = .error

    public struct Rendering: Sendable, Hashable {
        public var visual: FormatToken?
        public var spoken: FormatToken?
    }

    public enum OnUnavailable: String, Sendable, Hashable {
        case error
        case null
    }

    public init(source: Source, unit: Unit? = nil, format: FormatToken? = nil,
                rendering: Rendering? = nil, onUnavailable: OnUnavailable = .error) {
        self.source = source
        self.unit = unit
        self.format = format
        self.rendering = rendering
        self.onUnavailable = onUnavailable
    }

    var fieldRef: FieldRef {
        switch source {
        case .address(let address): return .address(address)
        case .derived(let id): return .derived(id)
        }
    }
}

// MARK: - Aggregates (§10.5)

/// A sibling section of the request with its own output slot, not a stage of
/// the row pipeline: an aggregate is a scalar, no row-level stage can consume
/// one, and sorting rows by a collection-wide constant is a no-op.
public struct AggregateSection: Sendable, Hashable {
    public var scope: AggregateScope
    public var values: [(alias: String, spec: AggregateSpec)]

    public init(scope: AggregateScope = .filtered, values: [(alias: String, spec: AggregateSpec)]) {
        self.scope = scope
        self.values = values
    }

    public static func == (lhs: AggregateSection, rhs: AggregateSection) -> Bool {
        lhs.scope == rhs.scope && lhs.values.map(\.alias) == rhs.values.map(\.alias)
            && lhs.values.map(\.spec) == rhs.values.map(\.spec)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(scope)
        for value in values { hasher.combine(value.alias); hasher.combine(value.spec) }
    }
}

public struct AggregateSpec: Sendable, Hashable {
    public var operation: AggregationOperation
    public var field: FieldRef?
    public var unit: Unit?
    public var format: FormatToken?

    public init(operation: AggregationOperation, field: FieldRef? = nil,
                unit: Unit? = nil, format: FormatToken? = nil) {
        self.operation = operation
        self.field = field
        self.unit = unit
        self.format = format
    }
}

// MARK: - Projection request (§10.2)

/// Binds to a namespace and a resource, not to a manifest snapshot. That is
/// what lets a request citing an older `schemaRevision` stay meaningful (§5.7)
/// instead of forcing an unnecessary re-inspection round trip.
public struct ProjectionRequest: Sendable {
    public var namespace: NamespaceID?
    public var schemaRevision: Int?
    public var resource: ResourceID
    /// nil projects the resource's root scope as a single row, which is how
    /// non-tabular documents are read.
    public var collection: Address?
    public var derive: [DerivedField] = []
    public var filter: PredicateNode?
    public var sort: [SortKey] = []
    public var selector: RowSelector?
    /// Ordered so output column order is the model's choice, deterministically.
    public var fields: [(alias: String, selection: FieldSelection)] = []
    public var aggregate: AggregateSection?
    public var presentationContext: PresentationContext

    public init(resource: ResourceID, presentationContext: PresentationContext) {
        self.resource = resource
        self.presentationContext = presentationContext
    }
}

// MARK: - Result (§13.1)

public struct ProjectionResult: Sendable {
    public var namespace: NamespaceID
    public var schemaRevision: Int
    public var resource: ResourceID
    public var effectivePresentationContext: PresentationContext
    public var rows: [RMATPValue]
    public var aggregates: [(alias: String, value: RMATPValue)]
    public var meta: Meta

    public struct Meta: Sendable {
        public var collectionRows: Int
        public var matchedRows: Int
        public var returnedRows: Int
        public var truncated: Bool
        /// Dormant fields that were cited and resolved to null rather than
        /// failing the request, because the request opted in via
        /// `onUnavailable: "null"`.
        public var unavailableAddresses: [Address]
        public var warnings: [String]
    }

    public var jsonValue: RMATPValue {
        var object = RMATPObject()
        object["namespace"] = .string(namespace.rawValue)
        object["schemaRevision"] = .integer(Int64(schemaRevision))
        object["resource"] = .string(resource.rawValue)
        object["effectivePresentationContext"] = effectivePresentationContext.jsonValue
        object["rows"] = .array(rows)
        if !aggregates.isEmpty {
            var aggregateObject = RMATPObject()
            for entry in aggregates { aggregateObject[entry.alias] = entry.value }
            object["aggregates"] = .object(aggregateObject)
        }
        var meta = RMATPObject()
        meta["collectionRows"] = .integer(Int64(self.meta.collectionRows))
        // matchedRows versus returnedRows is what lets a model say "12 of 34
        // matching hours" rather than implying it saw everything.
        meta["matchedRows"] = .integer(Int64(self.meta.matchedRows))
        meta["returnedRows"] = .integer(Int64(self.meta.returnedRows))
        meta["truncated"] = .bool(self.meta.truncated)
        if !self.meta.unavailableAddresses.isEmpty {
            meta["unavailableAddresses"] = .array(self.meta.unavailableAddresses.map { .integer(Int64($0)) })
        }
        if !self.meta.warnings.isEmpty {
            meta["warnings"] = .array(self.meta.warnings.map { .string($0) })
        }
        object["meta"] = .object(meta)
        return .object(object)
    }
}

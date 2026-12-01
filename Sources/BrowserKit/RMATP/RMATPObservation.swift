// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPObservation.swift
//  BrowserKit
//
//  RMATP §6.5: facts about *one resource*, kept structurally separate from the
//  schema metadata of §6.4 so a cached manifest can be reused with fresh
//  observations attached.
//
//  A single sample value is never enough. A `windDirection` sample of "NW"
//  conceals that the field is empty in 14 of 156 rows; a `shortForecast` sample
//  conceals whether the field has 8 distinct values or 42 — which is the single
//  fact that decides chart versus list. Nullability is reported as a count for
//  the same reason: "null in 34 of 156 rows" tells the model the UI needs an
//  empty state; "nullable: true" does not.
//

import Foundation

// MARK: - Field observation

public enum FieldObservation: Sendable, Hashable {
    case numeric(NumericSummary)
    case lowCardinalityText(TextDomainSummary)
    case highCardinalityText(TextSampleSummary)
    case temporal(TemporalSummary)
    case boolean(BooleanSummary)
    case structural(StructuralSummary)

    public struct NumericSummary: Sendable, Hashable {
        public var minimum: Double
        public var maximum: Double
        public var nullCount: Int
        public var rowCount: Int
        public var sampleValues: [Double]
        public var allIntegral: Bool
    }

    public struct TextDomainSummary: Sendable, Hashable {
        public var distinctCount: Int
        public var domainComplete: Bool
        public var values: [String]
        public var emptyCount: Int
        public var nullCount: Int
        public var rowCount: Int
    }

    public struct TextSampleSummary: Sendable, Hashable {
        public var distinctCount: Int
        public var domainComplete: Bool
        public var sampleValues: [String]
        public var emptyCount: Int
        public var nullCount: Int
        public var rowCount: Int
    }

    public struct TemporalSummary: Sendable, Hashable {
        public var earliest: String
        public var latest: String
        public var monotonic: Bool
        public var nullCount: Int
        public var rowCount: Int
    }

    public struct BooleanSummary: Sendable, Hashable {
        public var trueCount: Int
        public var falseCount: Int
        public var nullCount: Int
        public var rowCount: Int
    }

    public struct StructuralSummary: Sendable, Hashable {
        public var rowCount: Int
        public var nullCount: Int
        public var elementCount: Int?
    }

    public var rowCount: Int {
        switch self {
        case .numeric(let s): return s.rowCount
        case .lowCardinalityText(let s): return s.rowCount
        case .highCardinalityText(let s): return s.rowCount
        case .temporal(let s): return s.rowCount
        case .boolean(let s): return s.rowCount
        case .structural(let s): return s.rowCount
        }
    }

    public var nullCount: Int {
        switch self {
        case .numeric(let s): return s.nullCount
        case .lowCardinalityText(let s): return s.nullCount
        case .highCardinalityText(let s): return s.nullCount
        case .temporal(let s): return s.nullCount
        case .boolean(let s): return s.nullCount
        case .structural(let s): return s.nullCount
        }
    }

    var jsonValue: RMATPValue {
        var object = RMATPObject()
        switch self {
        case .numeric(let summary):
            object["minimum"] = numberValue(summary.minimum, integral: summary.allIntegral)
            object["maximum"] = numberValue(summary.maximum, integral: summary.allIntegral)
            object["nullCount"] = .integer(Int64(summary.nullCount))
            object["rowCount"] = .integer(Int64(summary.rowCount))
            object["sampleValues"] = .array(summary.sampleValues.map { numberValue($0, integral: summary.allIntegral) })
        case .lowCardinalityText(let summary):
            object["distinctCount"] = .integer(Int64(summary.distinctCount))
            object["domainComplete"] = .bool(summary.domainComplete)
            object["values"] = .array(summary.values.map { .string($0) })
            object["emptyCount"] = .integer(Int64(summary.emptyCount))
            object["nullCount"] = .integer(Int64(summary.nullCount))
            object["rowCount"] = .integer(Int64(summary.rowCount))
        case .highCardinalityText(let summary):
            object["distinctCount"] = .integer(Int64(summary.distinctCount))
            object["domainComplete"] = .bool(summary.domainComplete)
            object["sampleValues"] = .array(summary.sampleValues.map { .string($0) })
            object["emptyCount"] = .integer(Int64(summary.emptyCount))
            object["nullCount"] = .integer(Int64(summary.nullCount))
            object["rowCount"] = .integer(Int64(summary.rowCount))
        case .temporal(let summary):
            object["earliest"] = .string(summary.earliest)
            object["latest"] = .string(summary.latest)
            object["monotonic"] = .bool(summary.monotonic)
            object["nullCount"] = .integer(Int64(summary.nullCount))
            object["rowCount"] = .integer(Int64(summary.rowCount))
        case .boolean(let summary):
            object["trueCount"] = .integer(Int64(summary.trueCount))
            object["falseCount"] = .integer(Int64(summary.falseCount))
            object["nullCount"] = .integer(Int64(summary.nullCount))
            object["rowCount"] = .integer(Int64(summary.rowCount))
        case .structural(let summary):
            object["rowCount"] = .integer(Int64(summary.rowCount))
            object["nullCount"] = .integer(Int64(summary.nullCount))
            if let elementCount = summary.elementCount {
                object["elementCount"] = .integer(Int64(elementCount))
            }
        }
        return .object(object)
    }

    private func numberValue(_ value: Double, integral: Bool) -> RMATPValue {
        integral && abs(value) < 1e15 ? .integer(Int64(value)) : .double(value)
    }

    /// One-line rendering for the manifest listing (§6.3), where the whole
    /// point is that the model can see distributions without a second call.
    func listingSummary(semanticType: SemanticType?) -> String? {
        switch self {
        case .numeric(let summary):
            guard summary.rowCount > summary.nullCount else { return nil }
            let low = RMATPJSON.numberLiteral(summary.minimum)
            let high = RMATPJSON.numberLiteral(summary.maximum)
            var text = summary.minimum == summary.maximum ? low : "\(low)–\(high)"
            if summary.nullCount > 0 { text += " · null in \(summary.nullCount) of \(summary.rowCount)" }
            return text
        case .lowCardinalityText(let summary):
            var text = "complete: " + summary.values.prefix(12).joined(separator: " ")
            if summary.values.count > 12 { text += " …" }
            if summary.emptyCount > 0 { text += " · empty in \(summary.emptyCount)" }
            if summary.nullCount > 0 { text += " · null in \(summary.nullCount)" }
            return text
        case .highCardinalityText(let summary):
            var text = "\(summary.distinctCount) distinct"
            if let sample = summary.sampleValues.first {
                text += " · e.g. \"\(sample.prefix(40))\""
            }
            if summary.nullCount > 0 { text += " · null in \(summary.nullCount)" }
            return text
        case .temporal(let summary):
            var text = "\(summary.earliest) … \(summary.latest)"
            if summary.nullCount > 0 { text += " · null in \(summary.nullCount)" }
            _ = semanticType
            return text
        case .boolean(let summary):
            return "\(summary.trueCount) true / \(summary.falseCount) false"
        case .structural(let summary):
            guard let elementCount = summary.elementCount else { return nil }
            return "\(elementCount) elements"
        }
    }
}

// MARK: - Resource observation

/// What one payload revealed. Kept apart from the schema so that
/// `observationShapeHash` changing never triggers manifest regeneration (§4.2).
public struct RMATPObservationSet: Sendable {
    public let resource: ResourceID
    public var presentAddresses: Set<Address>
    public var summaries: [Address: FieldObservation]
    /// Rows actually present in this resource, per collection address.
    public var collectionRowCounts: [Address: Int]
    /// Present-path set + observed types for this resource (§4.2).
    public var shapeHash: String
}

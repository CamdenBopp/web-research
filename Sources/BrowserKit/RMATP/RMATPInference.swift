// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPInference.swift
//  BrowserKit
//
//  Structural inference: walks a decoded resource and produces the field drafts
//  the schema merges (§5.3), the collection detection of §5.5, and the
//  type-specific observation summaries of §6.5.
//
//  Two rules keep this honest. Collections merge element schemas across *all*
//  observed elements, not just the first — an irregular array whose fourth
//  element carries an extra key must still surface that key. And a field whose
//  semantic type cannot be inferred is reported as its primitive type rather
//  than guessed (§7); overlays are how you get better than mechanical.
//

import Foundation

// MARK: - Drafts

struct InferenceResult: Sendable {
    /// Ordered by first appearance in the document, so address allocation
    /// follows document order.
    var fields: [ResolvedDraft] = []
    var primaryCollectionPath: CanonicalPath?
    var observations: [CanonicalPath: FieldObservation] = [:]
    var collectionRowCounts: [CanonicalPath: Int] = [:]
    var shapeHash: String = ""

    /// One field as a single resource revealed it, before merging into the
    /// cumulative schema. Parents are named by path; the schema turns them into
    /// addresses, because only it owns allocation.
    struct ResolvedDraft: Sendable {
        var path: CanonicalPath
        var parentCollectionPath: CanonicalPath?
        var isCollection: Bool
        var types: Set<PrimitiveType>
        var semanticType: SemanticType?
        var enumDomain: [String]?
    }
}

// MARK: - Inference

enum RMATPInference {

    /// Walks `value`, returning drafts in document order plus per-field
    /// observations for this resource.
    static func infer(_ value: RMATPValue, options: Options = Options()) -> InferenceResult {
        var context = Context(options: options)
        context.walkRoot(value)

        var result = InferenceResult()
        result.fields = context.orderedPaths.map { path in
            let node = context.nodes[path]!
            let semanticType = node.inferredSemanticType(name: path.displayName)
            return InferenceResult.ResolvedDraft(
                path: path,
                parentCollectionPath: node.parentCollection,
                isCollection: node.isCollection,
                types: node.types,
                semanticType: semanticType,
                // Only an actual enum carries a persisted domain. Recording one
                // for every small-cardinality string would make a timestamp
                // field's values look like schema, so every fetch would "gain
                // information" and the manifest cache would never hit.
                enumDomain: semanticType == .enum ? node.enumDomain(limit: options.maxEnumDomainSize) : nil
            )
        }
        result.primaryCollectionPath = context.primaryCollection
        result.collectionRowCounts = context.collectionRowCounts
        for path in context.orderedPaths {
            if let observation = context.nodes[path]!.observation(limit: options.maxSampleValues) {
                result.observations[path] = observation
            }
        }

        // §4.2: present paths + observed types, and nothing about values.
        let shapeParts = context.orderedPaths.map { path in
            let types = context.nodes[path]!.types.map(\.rawValue).sorted().joined(separator: "|")
            return "\(path.description):\(types)"
        }
        result.shapeHash = StableHash.digest(shapeParts)
        return result
    }

    struct Options: Sendable {
        var maxDepth = RMATPBounds.maxDepth
        var maxListedPaths = RMATPBounds.maxListedPaths
        var maxSampleValues = RMATPBounds.maxSampleValues
        var maxEnumDomainSize = RMATPBounds.maxEnumDomainSize
        var mapKeyThreshold = RMATPBounds.mapKeyThreshold
        var mapHomogeneityThreshold = RMATPBounds.mapHomogeneityThreshold
    }

    // MARK: Accumulating node

    /// Per-path accumulator. One node aggregates every occurrence of a path
    /// across all rows of its collection, which is what makes the summaries
    /// distributions rather than samples.
    private struct Node {
        var types: Set<PrimitiveType> = []
        var isCollection = false
        var parentCollection: CanonicalPath?

        var occurrences = 0
        var nullCount = 0
        var emptyStringCount = 0

        var numericMin: Double?
        var numericMax: Double?
        var numericSamples: [Double] = []
        var allIntegral = true

        var distinctStrings: [String] = []
        var distinctStringsOverflowed = false
        var stringSamples: [String] = []

        var trueCount = 0
        var falseCount = 0

        var temporalEarliest: String?
        var temporalLatest: String?
        var temporalPrevious: String?
        var temporalMonotonic = true
        var temporalCount = 0

        var elementCount: Int?

        mutating func record(_ value: RMATPValue, limits: Options) {
            occurrences += 1
            switch value {
            case .null:
                types.insert(.null)
                nullCount += 1
            case .bool(let flag):
                types.insert(.boolean)
                if flag { trueCount += 1 } else { falseCount += 1 }
            case .integer(let integer):
                types.insert(.number)
                recordNumber(Double(integer), integral: true, limit: limits.maxSampleValues)
            case .double(let double):
                types.insert(.number)
                recordNumber(double, integral: double == double.rounded(), limit: limits.maxSampleValues)
            case .string(let text):
                types.insert(.string)
                recordString(text, limits: limits)
            case .array(let items):
                types.insert(.array)
                elementCount = (elementCount ?? 0) + items.count
            case .object:
                types.insert(.object)
            }
        }

        private mutating func recordNumber(_ value: Double, integral: Bool, limit: Int) {
            numericMin = min(numericMin ?? value, value)
            numericMax = max(numericMax ?? value, value)
            if !integral { allIntegral = false }
            if numericSamples.count < limit, !numericSamples.contains(value) {
                numericSamples.append(value)
            }
        }

        private mutating func recordString(_ text: String, limits: Options) {
            if text.isEmpty { emptyStringCount += 1 }

            if !distinctStringsOverflowed {
                if !distinctStrings.contains(text) {
                    if distinctStrings.count >= limits.maxEnumDomainSize {
                        distinctStringsOverflowed = true
                    } else {
                        distinctStrings.append(text)
                    }
                }
            }
            if stringSamples.count < limits.maxSampleValues, !text.isEmpty, !stringSamples.contains(text) {
                stringSamples.append(text)
            }

            if RMATPTemporal.parse(text) != nil {
                temporalCount += 1
                if temporalEarliest == nil || text < temporalEarliest! { temporalEarliest = text }
                if temporalLatest == nil || text > temporalLatest! { temporalLatest = text }
                if let previous = temporalPrevious, text < previous { temporalMonotonic = false }
                temporalPrevious = text
            }
        }

        /// Best-effort only. Name evidence alone is never enough to claim a
        /// unit-bearing type; the value has to agree.
        func inferredSemanticType(name: String) -> SemanticType? {
            let lower = name.lowercased()
            let nonNullTypes = types.subtracting([.null])

            if nonNullTypes == [.boolean] { return .boolean }

            if nonNullTypes == [.string] {
                if temporalCount > 0, temporalCount == occurrences - nullCount {
                    return RMATPTemporal.isDateOnly(temporalEarliest ?? "") ? .date : .timestamp
                }
                if let sample = stringSamples.first {
                    if sample.hasPrefix("http://") || sample.hasPrefix("https://") { return .url }
                    if sample.contains("@"), sample.contains("."), !sample.contains(" ") { return .email }
                }
                if lower.hasSuffix("id") || lower.hasSuffix("uuid") || lower == "$key" { return .identifier }
                // A small closed domain over many rows is an enum; a small
                // domain over three rows is just three rows.
                if !distinctStringsOverflowed, distinctStrings.count <= 24,
                   occurrences >= distinctStrings.count * 3, occurrences >= 8 {
                    return .enum
                }
                return .plainText
            }

            if nonNullTypes == [.number] {
                if lower.contains("latitude") || lower == "lat" { return .latitude }
                if lower.contains("longitude") || lower == "lon" || lower == "lng" { return .longitude }
                if lower.contains("temperature") || lower.contains("dewpoint") || lower.hasSuffix("temp") {
                    return .temperature
                }
                if lower.contains("percent") || lower.contains("probability") || lower.contains("humidity") {
                    if let low = numericMin, let high = numericMax, low >= 0, high <= 100 { return .percentage }
                }
                if lower.contains("pressure") { return .pressure }
                if lower.contains("speed") || lower.contains("velocity") { return .speed }
                if lower.contains("count") || lower.hasPrefix("num") || lower.hasSuffix("count") { return .count }
                // Unrecognised numbers stay numbers. Reporting the primitive is
                // required; guessing produces confident, wrong formatting.
                return nil
            }

            return nil
        }

        func enumDomain(limit: Int) -> [String]? {
            guard !distinctStringsOverflowed, !distinctStrings.isEmpty,
                  distinctStrings.count <= limit else { return nil }
            return distinctStrings
        }

        func observation(limit: Int) -> FieldObservation? {
            guard occurrences > 0 else { return nil }
            let nonNullTypes = types.subtracting([.null])

            if nonNullTypes == [.number], let low = numericMin, let high = numericMax {
                return .numeric(.init(
                    minimum: low, maximum: high,
                    nullCount: nullCount, rowCount: occurrences,
                    sampleValues: numericSamples, allIntegral: allIntegral
                ))
            }

            if nonNullTypes == [.boolean] {
                return .boolean(.init(
                    trueCount: trueCount, falseCount: falseCount,
                    nullCount: nullCount, rowCount: occurrences
                ))
            }

            if nonNullTypes == [.string] {
                if temporalCount > 0, temporalCount == occurrences - nullCount,
                   let earliest = temporalEarliest, let latest = temporalLatest {
                    return .temporal(.init(
                        earliest: earliest, latest: latest,
                        monotonic: temporalMonotonic,
                        nullCount: nullCount, rowCount: occurrences
                    ))
                }
                if !distinctStringsOverflowed, distinctStrings.count <= 24 {
                    return .lowCardinalityText(.init(
                        distinctCount: distinctStrings.count,
                        domainComplete: true,
                        values: distinctStrings,
                        emptyCount: emptyStringCount,
                        nullCount: nullCount,
                        rowCount: occurrences
                    ))
                }
                return .highCardinalityText(.init(
                    distinctCount: distinctStrings.count,
                    domainComplete: !distinctStringsOverflowed,
                    sampleValues: Array(stringSamples.prefix(limit)),
                    emptyCount: emptyStringCount,
                    nullCount: nullCount,
                    rowCount: occurrences
                ))
            }

            return .structural(.init(
                rowCount: occurrences,
                nullCount: nullCount,
                elementCount: elementCount
            ))
        }
    }

    // MARK: Walker

    private struct Context {
        let options: Options
        var nodes: [CanonicalPath: Node] = [:]
        var orderedPaths: [CanonicalPath] = []
        var collectionRowCounts: [CanonicalPath: Int] = [:]
        var primaryCollection: CanonicalPath?
        var primaryCollectionRows = 0
        var budgetExhausted = false

        mutating func walkRoot(_ value: RMATPValue) {
            switch value {
            case .object(let object):
                for (key, child) in object.entries {
                    walk(child, path: CanonicalPath([.key(key)]), parentCollection: nil, depth: 1)
                }
            case .array:
                // A root-level array has no name to address. Callers wrap it
                // (see RMATPResourceDecoder) so this is a defensive path only.
                walk(value, path: CanonicalPath([.key("items")]), parentCollection: nil, depth: 1)
            default:
                walk(value, path: CanonicalPath([.key("value")]), parentCollection: nil, depth: 1)
            }
        }

        mutating func walk(
            _ value: RMATPValue,
            path: CanonicalPath,
            parentCollection: CanonicalPath?,
            depth: Int
        ) {
            guard depth <= options.maxDepth, !budgetExhausted else { return }
            guard path.description.count <= RMATPBounds.maxPathLength else { return }

            // Read the limits out of `self` up front: mutating a node while
            // the closure still reads `self.options` is an exclusivity error.
            let limits = options

            // Collection: an array whose elements are objects.
            if case .array(let items) = value, items.contains(where: { $0.asObject != nil }) {
                let collectionPath = path.markingLastAsCollection()
                touch(collectionPath, parentCollection: parentCollection, isCollection: true)
                nodes[collectionPath]?.record(value, limits: limits)
                collectionRowCounts[collectionPath] = items.count
                noteCandidatePrimary(collectionPath, rows: items.count)

                for element in items {
                    guard let object = element.asObject else { continue }
                    for (key, child) in object.entries {
                        walk(child,
                             path: collectionPath.appending(.key(key)),
                             parentCollection: collectionPath,
                             depth: depth + 1)
                    }
                }
                return
            }

            // Map-shaped object: keys are data, not schema (§5.5).
            if case .object(let object) = value, isMapShaped(object) {
                let collectionPath = path.markingLastAsCollection()
                touch(collectionPath, parentCollection: parentCollection, isCollection: true)
                nodes[collectionPath]?.record(value, limits: limits)
                nodes[collectionPath]?.elementCount = object.count
                collectionRowCounts[collectionPath] = object.count
                noteCandidatePrimary(collectionPath, rows: object.count)

                let keyPath = collectionPath.appending(.mapKey)
                touch(keyPath, parentCollection: collectionPath, isCollection: false)
                for key in object.keys {
                    nodes[keyPath]?.record(.string(key), limits: limits)
                }

                for (_, element) in object.entries {
                    guard let elementObject = element.asObject else {
                        // Map of scalars: the value itself is the single field.
                        let valuePath = collectionPath.appending(.key("value"))
                        touch(valuePath, parentCollection: collectionPath, isCollection: false)
                        nodes[valuePath]?.record(element, limits: limits)
                        continue
                    }
                    for (key, child) in elementObject.entries {
                        walk(child,
                             path: collectionPath.appending(.key(key)),
                             parentCollection: collectionPath,
                             depth: depth + 1)
                    }
                }
                return
            }

            touch(path, parentCollection: parentCollection, isCollection: false)
            nodes[path]?.record(value, limits: limits)

            if case .object(let object) = value {
                for (key, child) in object.entries {
                    walk(child,
                         path: path.appending(.key(key)),
                         parentCollection: parentCollection,
                         depth: depth + 1)
                }
            }
        }

        /// §5.5: at least `mapKeyThreshold` siblings, data-like or unstable
        /// keys, and homogeneous values.
        func isMapShaped(_ object: RMATPObject) -> Bool {
            guard object.count >= options.mapKeyThreshold else { return false }

            let dataLikeKeys = object.keys.filter(isDataLikeKey).count
            guard Double(dataLikeKeys) / Double(object.count) >= options.mapHomogeneityThreshold else {
                return false
            }

            // Homogeneity: values share a compatible shape.
            var shapes: [String: Int] = [:]
            for (_, value) in object.entries {
                shapes[shapeSignature(value), default: 0] += 1
            }
            guard let dominant = shapes.values.max() else { return false }
            return Double(dominant) / Double(object.count) >= options.mapHomogeneityThreshold
        }

        func isDataLikeKey(_ key: String) -> Bool {
            if key.allSatisfy({ $0.isNumber }) { return true }
            if BindingKey.isUUID(key) { return true }
            if BindingKey.isDateLike(key) { return true }
            if RMATPTemporal.parse(key) != nil { return true }
            // Ticker- or code-shaped: short, all caps, no separators.
            if key.count <= 6, key.allSatisfy({ $0.isUppercase || $0.isNumber }), key.contains(where: \.isLetter) {
                return true
            }
            return false
        }

        func shapeSignature(_ value: RMATPValue) -> String {
            switch value {
            case .object(let object): return "object:" + object.keys.sorted().joined(separator: ",")
            case .array: return "array"
            case .null: return "null"
            case .bool: return "boolean"
            case .integer, .double: return "number"
            case .string: return "string"
            }
        }

        mutating func noteCandidatePrimary(_ path: CanonicalPath, rows: Int) {
            // The largest top-level-ish collection is the best mechanical
            // guess; an overlay overrides it (§14.2).
            let depth = path.segments.count
            let currentDepth = primaryCollection?.segments.count ?? Int.max
            if depth < currentDepth || (depth == currentDepth && rows > primaryCollectionRows) {
                primaryCollection = path
                primaryCollectionRows = rows
            }
        }

        mutating func touch(_ path: CanonicalPath, parentCollection: CanonicalPath?, isCollection: Bool) {
            if nodes[path] == nil {
                guard orderedPaths.count < options.maxListedPaths else {
                    budgetExhausted = true
                    return
                }
                var node = Node()
                node.parentCollection = parentCollection
                node.isCollection = isCollection
                nodes[path] = node
                orderedPaths.append(path)
            } else if isCollection {
                nodes[path]!.isCollection = true
            }
        }
    }
}

// MARK: - Temporal parsing

/// ISO 8601 recognition, used both for semantic-type inference and for
/// evaluating time-relative predicates against `evaluationTime`.
enum RMATPTemporal {

    static func parse(_ text: String) -> Date? {
        guard text.count >= 8, text.count <= 40 else { return nil }
        guard let first = text.first, first.isNumber else { return nil }

        for formatter in formatters {
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }

    static func isDateOnly(_ text: String) -> Bool {
        text.count == 10 && !text.contains("T") && text.filter { $0 == "-" }.count == 2
    }

    /// Fixed-format parsers in most-specific-first order. `en_US_POSIX` + UTC
    /// keeps parsing independent of ambient locale, which §8.1 requires.
    private static let formatters: [DateFormatter] = [
        "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
        "yyyy-MM-dd'T'HH:mm:ssXXXXX",
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd'T'HH:mmXXXXX",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = format
        return formatter
    }
}

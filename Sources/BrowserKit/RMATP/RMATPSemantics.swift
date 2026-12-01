// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPSemantics.swift
//  BrowserKit
//
//  RMATP §7 (semantic types), §9 (capabilities) and the closed vocabularies of
//  §12 (units and formats).
//
//  Every token in here is closed on purpose (§2.1). A model given the example
//  "time.short" will eventually emit "time-friendly"; enumerating the set and
//  advertising it per semantic type is what turns that from a silent wrong
//  answer into an `unsupportedFormat` error carrying the valid list.
//

import Foundation

// MARK: - Primitive types

public enum PrimitiveType: String, Sendable, Codable, Hashable, CaseIterable {
    case null, boolean, number, string, object, array
}

// MARK: - Semantic types (§7)

public enum SemanticType: Sendable, Codable, Hashable, CustomStringConvertible {
    case temperature, percentage, speed, distance, mass
    case currency, latitude, longitude, bearing, pressure
    case timestamp, date, time, duration, timeZone
    case url, email, phone, identifier, `enum`
    case plainText, markdown, html, boolean, count
    /// Implementation-defined types. §7 requires these be namespaced.
    case extended(String)

    public var description: String {
        switch self {
        case .temperature: return "temperature"
        case .percentage: return "percentage"
        case .speed: return "speed"
        case .distance: return "distance"
        case .mass: return "mass"
        case .currency: return "currency"
        case .latitude: return "latitude"
        case .longitude: return "longitude"
        case .bearing: return "bearing"
        case .pressure: return "pressure"
        case .timestamp: return "timestamp"
        case .date: return "date"
        case .time: return "time"
        case .duration: return "duration"
        case .timeZone: return "timeZone"
        case .url: return "url"
        case .email: return "email"
        case .phone: return "phone"
        case .identifier: return "identifier"
        case .enum: return "enum"
        case .plainText: return "plainText"
        case .markdown: return "markdown"
        case .html: return "html"
        case .boolean: return "boolean"
        case .count: return "count"
        case .extended(let name): return name
        }
    }

    public init?(name: String) {
        let all: [SemanticType] = [
            .temperature, .percentage, .speed, .distance, .mass,
            .currency, .latitude, .longitude, .bearing, .pressure,
            .timestamp, .date, .time, .duration, .timeZone,
            .url, .email, .phone, .identifier, .enum,
            .plainText, .markdown, .html, .boolean, .count,
        ]
        if let match = all.first(where: { $0.description == name }) {
            self = match
            return
        }
        // Namespaced extensions only — a bare unknown name is a typo, not a type.
        guard name.contains("."), name.hasPrefix("x.") else { return nil }
        self = .extended(name)
    }

    var isTemporal: Bool {
        switch self {
        case .timestamp, .date, .time: return true
        default: return false
        }
    }

    var isNumeric: Bool {
        switch self {
        case .temperature, .percentage, .speed, .distance, .mass,
             .currency, .latitude, .longitude, .bearing, .pressure,
             .duration, .count:
            return true
        default: return false
        }
    }

    /// §7: semantic type determines which units a field may advertise.
    var defaultUnits: [Unit] {
        switch self {
        case .temperature: return [.celsius, .fahrenheit, .kelvin]
        case .speed: return [.metersPerSecond, .kilometersPerHour, .milesPerHour, .knots]
        case .distance: return [.meter, .kilometer, .mile, .foot]
        case .mass: return [.gram, .kilogram, .pound, .ounce]
        case .pressure: return [.pascal, .hectopascal, .millibar, .inchOfMercury]
        case .duration: return [.second, .minute, .hour, .day]
        default: return []
        }
    }

    var defaultCanonicalUnit: Unit? { defaultUnits.first }

    /// §12.2: formats are enumerated per semantic type.
    var defaultFormats: [FormatToken] {
        switch self {
        case .timestamp:
            return [.dateShort, .dateMedium, .timeShort, .timeWithZone,
                    .dateTimeShort, .dateTimeRelative, .iso8601]
        case .date:
            return [.dateShort, .dateMedium, .iso8601]
        case .time:
            return [.timeShort, .timeWithZone]
        case .temperature:
            return [.numberInteger, .numberOneDecimal, .temperatureCompact, .temperatureSpoken]
        case .percentage:
            return [.numberInteger, .percentCompact, .percentSpoken]
        case .speed:
            return [.numberInteger, .numberOneDecimal, .speedCompact, .speedSpoken]
        case .distance, .mass, .pressure:
            return [.numberInteger, .numberOneDecimal, .numberTwoDecimal, .measurementCompact, .measurementSpoken]
        case .duration:
            return [.numberInteger, .durationCompact, .durationSpoken]
        case .currency:
            return [.numberTwoDecimal, .currencyCompact]
        case .bearing:
            return [.directionAbbreviated, .directionFull, .numberInteger]
        case .latitude, .longitude:
            return [.numberTwoDecimal, .numberFourDecimal]
        case .count:
            return [.numberInteger, .numberCompact]
        case .boolean:
            return [.booleanTrueFalse, .booleanYesNo]
        case .plainText, .markdown, .html, .url, .email, .phone, .identifier, .enum, .timeZone:
            return [.textPlain]
        case .extended:
            return [.textPlain]
        }
    }

    /// §7: `atOrAfterEvaluationTime` is available on `timestamp`; it MUST NOT
    /// be advertised on `plainText`.
    var defaultPredicates: [PredicateOperation] {
        var operations: [PredicateOperation] = [.equals, .notEquals, .isNull, .isNotNull, .inSet]
        if isNumeric || isTemporal {
            operations += [.greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual]
        }
        if isTemporal {
            operations += [.atOrAfterEvaluationTime, .beforeEvaluationTime]
        }
        switch self {
        case .plainText, .markdown, .html, .url, .email, .phone, .identifier, .enum:
            operations.append(.contains)
        default: break
        }
        return operations
    }

    /// Predicates available when inference could not assign a semantic type.
    /// §7 requires falling back to the primitive rather than guessing.
    static func predicates(forPrimitives types: Set<PrimitiveType>) -> [PredicateOperation] {
        var operations: [PredicateOperation] = [.equals, .notEquals, .isNull, .isNotNull, .inSet]
        if types.contains(.number) {
            operations += [.greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual]
        }
        if types.contains(.string) {
            operations.append(.contains)
        }
        return operations
    }

    static func formats(forPrimitives types: Set<PrimitiveType>) -> [FormatToken] {
        var formats: [FormatToken] = [.textPlain]
        if types.contains(.number) {
            formats += [.numberInteger, .numberOneDecimal, .numberTwoDecimal, .numberCompact]
        }
        if types.contains(.boolean) {
            formats += [.booleanTrueFalse, .booleanYesNo]
        }
        return formats
    }
}

// MARK: - Units (§12.3)

public enum Unit: String, Sendable, Codable, Hashable, CaseIterable {
    // Temperature. Difference quantities take distinct units, since converting
    // a temperature difference is not the same operation as converting a
    // temperature.
    case celsius, fahrenheit, kelvin
    case celsiusDelta, fahrenheitDelta, kelvinDelta
    // Speed
    case metersPerSecond, kilometersPerHour, milesPerHour, knots
    // Distance
    case meter, kilometer, mile, foot
    // Mass
    case gram, kilogram, pound, ounce
    // Pressure
    case pascal, hectopascal, millibar, inchOfMercury
    // Duration
    case second, minute, hour, day

    var dimension: Dimension {
        switch self {
        case .celsius, .fahrenheit, .kelvin: return .temperature
        case .celsiusDelta, .fahrenheitDelta, .kelvinDelta: return .temperatureDelta
        case .metersPerSecond, .kilometersPerHour, .milesPerHour, .knots: return .speed
        case .meter, .kilometer, .mile, .foot: return .distance
        case .gram, .kilogram, .pound, .ounce: return .mass
        case .pascal, .hectopascal, .millibar, .inchOfMercury: return .pressure
        case .second, .minute, .hour, .day: return .duration
        }
    }

    enum Dimension: Sendable, Hashable {
        case temperature, temperatureDelta, speed, distance, mass, pressure, duration
    }

    /// The abbreviation a compact format appends.
    var symbol: String {
        switch self {
        case .celsius, .celsiusDelta: return "°C"
        case .fahrenheit, .fahrenheitDelta: return "°F"
        case .kelvin, .kelvinDelta: return "K"
        case .metersPerSecond: return "m/s"
        case .kilometersPerHour: return "km/h"
        case .milesPerHour: return "mph"
        case .knots: return "kn"
        case .meter: return "m"
        case .kilometer: return "km"
        case .mile: return "mi"
        case .foot: return "ft"
        case .gram: return "g"
        case .kilogram: return "kg"
        case .pound: return "lb"
        case .ounce: return "oz"
        case .pascal: return "Pa"
        case .hectopascal: return "hPa"
        case .millibar: return "mbar"
        case .inchOfMercury: return "inHg"
        case .second: return "s"
        case .minute: return "min"
        case .hour: return "h"
        case .day: return "d"
        }
    }

    /// Spelled-out singular/plural for spoken renderings (§12.4). Never
    /// assembled by the model — that is how you get "1 mph mph".
    func spokenName(plural: Bool) -> String {
        let singular: String
        switch self {
        case .celsius, .celsiusDelta: singular = "degree Celsius"
        case .fahrenheit, .fahrenheitDelta: singular = "degree Fahrenheit"
        case .kelvin, .kelvinDelta: singular = "kelvin"
        case .metersPerSecond: singular = "meter per second"
        case .kilometersPerHour: singular = "kilometer per hour"
        case .milesPerHour: singular = "mile per hour"
        case .knots: singular = "knot"
        case .meter: singular = "meter"
        case .kilometer: singular = "kilometer"
        case .mile: singular = "mile"
        case .foot: singular = "foot"
        case .gram: singular = "gram"
        case .kilogram: singular = "kilogram"
        case .pound: singular = "pound"
        case .ounce: singular = "ounce"
        case .pascal: singular = "pascal"
        case .hectopascal: singular = "hectopascal"
        case .millibar: singular = "millibar"
        case .inchOfMercury: singular = "inch of mercury"
        case .second: singular = "second"
        case .minute: singular = "minute"
        case .hour: singular = "hour"
        case .day: singular = "day"
        }
        guard plural else { return singular }
        switch self {
        case .celsius, .celsiusDelta: return "degrees Celsius"
        case .fahrenheit, .fahrenheitDelta: return "degrees Fahrenheit"
        case .foot: return "feet"
        case .inchOfMercury: return "inches of mercury"
        case .metersPerSecond: return "meters per second"
        case .kilometersPerHour: return "kilometers per hour"
        case .milesPerHour: return "miles per hour"
        default: return singular + "s"
        }
    }

    /// The unit a `unitSystem` preference resolves to for this dimension.
    /// `canonical` resolves to nothing, which leaves each field in its own
    /// declared unit — the only safe default when the caller expressed no
    /// preference.
    static func preferred(for dimension: Dimension, system: UnitSystem) -> Unit? {
        guard system != .canonical else { return nil }
        switch (dimension, system) {
        case (.temperature, .metric): return .celsius
        case (.temperature, .us): return .fahrenheit
        case (.temperatureDelta, .metric): return .celsiusDelta
        case (.temperatureDelta, .us): return .fahrenheitDelta
        case (.speed, .metric): return .kilometersPerHour
        case (.speed, .us): return .milesPerHour
        case (.distance, .metric): return .kilometer
        case (.distance, .us): return .mile
        case (.mass, .metric): return .kilogram
        case (.mass, .us): return .pound
        case (.pressure, .metric): return .hectopascal
        case (.pressure, .us): return .inchOfMercury
        case (.duration, _), (_, .canonical): return nil
        }
    }
}

public enum UnitSystem: String, Sendable, Codable, Hashable, CaseIterable {
    case metric, us
    /// Leave values in each field's canonical unit.
    case canonical
}

// MARK: - Format tokens (§12.2)

public enum FormatToken: String, Sendable, Codable, Hashable, CaseIterable {
    case textPlain = "text.plain"

    case numberInteger = "number.integer"
    case numberOneDecimal = "number.oneDecimal"
    case numberTwoDecimal = "number.twoDecimal"
    case numberFourDecimal = "number.fourDecimal"
    case numberCompact = "number.compact"

    case dateShort = "date.short"
    case dateMedium = "date.medium"
    case timeShort = "time.short"
    case timeWithZone = "time.withZone"
    case dateTimeShort = "dateTime.short"
    case dateTimeRelative = "dateTime.relative"
    case iso8601 = "dateTime.iso8601"

    case temperatureCompact = "temperature.compact"
    case temperatureSpoken = "temperature.spoken"
    case percentCompact = "percent.compact"
    case percentSpoken = "percent.spoken"
    case speedCompact = "speed.compact"
    case speedSpoken = "speed.spoken"
    case measurementCompact = "measurement.compact"
    case measurementSpoken = "measurement.spoken"
    case durationCompact = "duration.compact"
    case durationSpoken = "duration.spoken"
    case currencyCompact = "currency.compact"

    case directionAbbreviated = "direction.abbreviated"
    case directionFull = "direction.full"

    case booleanTrueFalse = "boolean.trueFalse"
    case booleanYesNo = "boolean.yesNo"

    /// Spoken variants exist to be requested via `rendering.spoken`; flagging
    /// them lets the runtime warn when one is used as a visual format.
    var isSpokenForm: Bool {
        switch self {
        case .temperatureSpoken, .percentSpoken, .speedSpoken,
             .measurementSpoken, .durationSpoken, .directionFull:
            return true
        default:
            return false
        }
    }
}

// MARK: - Operations

public enum PredicateOperation: String, Sendable, Codable, Hashable, CaseIterable {
    case equals, notEquals
    case greaterThan, greaterThanOrEqual, lessThan, lessThanOrEqual
    case isNull, isNotNull
    case inSet, contains
    /// §8.2: named against evaluation time, never the wall clock, so that
    /// extraction stays a pure function and fixtures can pin time.
    case atOrAfterEvaluationTime, beforeEvaluationTime

    var takesValue: Bool {
        switch self {
        case .isNull, .isNotNull, .atOrAfterEvaluationTime, .beforeEvaluationTime: return false
        default: return true
        }
    }

    var requiresComparableOperand: Bool {
        switch self {
        case .greaterThan, .greaterThanOrEqual, .lessThan, .lessThanOrEqual: return true
        default: return false
        }
    }
}

public enum DerivedOperation: String, Sendable, Codable, Hashable, CaseIterable {
    case add, subtract, multiply, divide
    case coalesce
    case roundTo
    case dateComponent
}

public enum AggregationOperation: String, Sendable, Codable, Hashable, CaseIterable {
    case count, min, max, sum, average, distinctCount, modeValue

    /// `count` is the only aggregation that does not name a field.
    var requiresField: Bool { self != .count }
}

public enum RowSelectorForm: String, Sendable, Codable, Hashable, CaseIterable {
    case offsetCount, first, last, range
}

public enum SortDirection: String, Sendable, Codable, Hashable {
    case ascending, descending
}

public enum NullOrdering: String, Sendable, Codable, Hashable {
    case nullsFirst, nullsLast
}

public enum AggregateScope: String, Sendable, Codable, Hashable, CaseIterable {
    /// Every row, ignoring filters.
    case collection
    /// Rows surviving the filter, before windowing. The default, because "the
    /// low tonight" means across tonight, not across the twelve rows on screen.
    case filtered
    /// Only the rows returned.
    case windowed
}

// MARK: - Capabilities (§9)

/// What this runtime accepts. Advertised in every manifest so the model never
/// has to encode which implementation it is talking to.
public struct RMATPCapabilities: Sendable, Hashable {
    public var rowSelectors: [RowSelectorForm]
    public var predicates: [PredicateOperation]
    public var booleanCombinators: [String]
    public var sortSupported: Bool
    public var sortMaxKeys: Int
    public var derivedOperations: [DerivedOperation]
    public var aggregations: [AggregationOperation]
    public var grouping: Bool
    public var unitConversion: Bool
    public var accessibilityRendering: Bool
    public var transformEngines: [String]

    /// The RMATP-Core-1 profile (§17.1). Grouping, joins, multi-phase
    /// derivation, and transform engines are all §15 extensions and are
    /// advertised as absent rather than silently unimplemented.
    public static let core = RMATPCapabilities(
        rowSelectors: [.offsetCount, .first, .last, .range],
        predicates: PredicateOperation.allCases,
        booleanCombinators: ["all", "any", "not"],
        sortSupported: true,
        sortMaxKeys: 3,
        derivedOperations: DerivedOperation.allCases,
        aggregations: AggregationOperation.allCases,
        grouping: false,
        unitConversion: true,
        accessibilityRendering: true,
        transformEngines: []
    )

    var jsonValue: RMATPValue {
        var object = RMATPObject()
        object["rowSelectors"] = .array(rowSelectors.map { .string($0.rawValue) })
        object["predicates"] = .array(predicates.map { .string($0.rawValue) })
        object["booleanCombinators"] = .array(booleanCombinators.map { .string($0) })
        object["sort"] = .object(RMATPObject([
            ("supported", .bool(sortSupported)),
            ("maxKeys", .integer(Int64(sortMaxKeys))),
        ]))
        object["derivedOperations"] = .array(derivedOperations.map { .string($0.rawValue) })
        object["aggregations"] = .array(aggregations.map { .string($0.rawValue) })
        object["grouping"] = .bool(grouping)
        object["unitConversion"] = .bool(unitConversion)
        object["accessibilityRendering"] = .bool(accessibilityRendering)
        object["transformEngines"] = .array(transformEngines.map { .string($0) })
        return .object(object)
    }
}

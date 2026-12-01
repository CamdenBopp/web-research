// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPFormatting.swift
//  BrowserKit
//
//  RMATP §12: unit conversion, the closed format vocabulary, and the
//  visual/spoken rendering pairs.
//
//  The model does no time zone conversion, unit conversion, localization, or
//  string formatting. It also never authors the spoken string — that is how you
//  get "1 mph mph". It chooses an intent (`direction.abbreviated` for the axis,
//  `direction.full` for the screen reader) and the runtime produces both.
//

import Foundation

enum RMATPFormatting {

    // MARK: - Unit conversion (§12.3)

    /// Conversion is performed against the field's *declared* canonical unit.
    /// A runtime must never infer units from field names at conversion time.
    static func convert(_ value: Double, from source: Unit, to target: Unit) -> Double? {
        guard source.dimension == target.dimension else { return nil }
        if source == target { return value }

        switch source.dimension {
        case .temperature:
            let kelvin: Double
            switch source {
            case .celsius: kelvin = value + 273.15
            case .fahrenheit: kelvin = (value - 32) * 5 / 9 + 273.15
            default: kelvin = value
            }
            switch target {
            case .celsius: return kelvin - 273.15
            case .fahrenheit: return (kelvin - 273.15) * 9 / 5 + 32
            default: return kelvin
            }

        case .temperatureDelta:
            // A difference converts by ratio only — no offset. Conflating this
            // with an absolute temperature is exactly why the delta units exist.
            let kelvinDelta: Double
            switch source {
            case .celsiusDelta, .kelvinDelta: kelvinDelta = value
            case .fahrenheitDelta: kelvinDelta = value * 5 / 9
            default: kelvinDelta = value
            }
            switch target {
            case .celsiusDelta, .kelvinDelta: return kelvinDelta
            case .fahrenheitDelta: return kelvinDelta * 9 / 5
            default: return kelvinDelta
            }

        default:
            guard let sourceFactor = baseFactor(source), let targetFactor = baseFactor(target) else {
                return nil
            }
            return value * sourceFactor / targetFactor
        }
    }

    /// Multiplier into each dimension's base unit (m/s, m, g, Pa, s).
    private static func baseFactor(_ unit: Unit) -> Double? {
        switch unit {
        case .metersPerSecond: return 1
        case .kilometersPerHour: return 1 / 3.6
        case .milesPerHour: return 0.44704
        case .knots: return 0.514444
        case .meter: return 1
        case .kilometer: return 1_000
        case .mile: return 1_609.344
        case .foot: return 0.3048
        case .gram: return 1
        case .kilogram: return 1_000
        case .pound: return 453.59237
        case .ounce: return 28.349523125
        case .pascal: return 1
        case .hectopascal: return 100
        case .millibar: return 100
        case .inchOfMercury: return 3_386.389
        case .second: return 1
        case .minute: return 60
        case .hour: return 3_600
        case .day: return 86_400
        default: return nil
        }
    }

    // MARK: - Formatting (§12.2)

    /// Applies a format token. Returns nil when the token cannot apply to the
    /// value at hand (a date format on a string that is not a date), which the
    /// caller reports as `typeMismatch` rather than emitting something wrong.
    static func format(
        _ value: RMATPValue,
        token: FormatToken,
        unit: Unit?,
        context: PresentationContext
    ) -> RMATPValue? {
        if value.isNull { return .null }

        switch token {
        case .textPlain:
            return value.scalarDescription.map { .string($0) } ?? value

        case .numberInteger:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number.rounded(), fractionDigits: 0, context: context))
        case .numberOneDecimal:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number, fractionDigits: 1, context: context))
        case .numberTwoDecimal:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number, fractionDigits: 2, context: context))
        case .numberFourDecimal:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number, fractionDigits: 4, context: context))
        case .numberCompact:
            guard let number = value.asDouble else { return nil }
            return .string(compactNumber(number, context: context))

        case .dateShort, .dateMedium, .timeShort, .timeWithZone, .dateTimeShort, .dateTimeRelative, .iso8601:
            guard let text = value.asString, let date = RMATPTemporal.parse(text) else { return nil }
            return .string(formatDate(date, token: token, context: context))

        case .temperatureCompact:
            guard let number = value.asDouble else { return nil }
            let rounded = decimalString(number.rounded(), fractionDigits: 0, context: context)
            return .string(rounded + (unit?.symbol ?? "°"))
        case .temperatureSpoken:
            guard let number = value.asDouble else { return nil }
            return .string(spokenMeasurement(number, unit: unit ?? .celsius, context: context))

        case .percentCompact:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number.rounded(), fractionDigits: 0, context: context) + "%")
        case .percentSpoken:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number.rounded(), fractionDigits: 0, context: context) + " percent")

        case .speedCompact, .measurementCompact:
            guard let number = value.asDouble else { return nil }
            let digits = abs(number) < 10 && number != number.rounded() ? 1 : 0
            var text = decimalString(number, fractionDigits: digits, context: context)
            if let unit { text += " " + unit.symbol }
            return .string(text)
        case .speedSpoken, .measurementSpoken:
            guard let number = value.asDouble, let unit else { return nil }
            return .string(spokenMeasurement(number, unit: unit, context: context))

        case .durationCompact:
            guard let number = value.asDouble else { return nil }
            return .string(compactDuration(number, unit: unit ?? .second))
        case .durationSpoken:
            guard let number = value.asDouble, let unit else { return nil }
            return .string(spokenMeasurement(number, unit: unit, context: context))

        case .currencyCompact:
            guard let number = value.asDouble else { return nil }
            return .string(decimalString(number, fractionDigits: 2, context: context))

        case .directionAbbreviated:
            return compassText(value, full: false).map { .string($0) }
        case .directionFull:
            return compassText(value, full: true).map { .string($0) }

        case .booleanTrueFalse:
            guard let flag = value.asBool else { return nil }
            return .string(flag ? "true" : "false")
        case .booleanYesNo:
            guard let flag = value.asBool else { return nil }
            return .string(flag ? "Yes" : "No")
        }
    }

    // MARK: Numbers

    /// Locale-aware but deterministic: same context in, same string out.
    static func decimalString(_ value: Double, fractionDigits: Int, context: PresentationContext) -> String {
        let formatter = NumberFormatter()
        formatter.locale = context.resolvedLocale
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        formatter.usesGroupingSeparator = abs(value) >= 10_000
        return formatter.string(from: NSNumber(value: value)) ?? RMATPJSON.numberLiteral(value)
    }

    static func compactNumber(_ value: Double, context: PresentationContext) -> String {
        let magnitude = abs(value)
        switch magnitude {
        case 1_000_000_000...:
            return decimalString(value / 1_000_000_000, fractionDigits: 1, context: context) + "B"
        case 1_000_000...:
            return decimalString(value / 1_000_000, fractionDigits: 1, context: context) + "M"
        case 10_000...:
            return decimalString(value / 1_000, fractionDigits: 1, context: context) + "K"
        default:
            return decimalString(value, fractionDigits: value == value.rounded() ? 0 : 1, context: context)
        }
    }

    /// Pluralization lives here, not in the model. "1 mile per hour",
    /// "0 miles per hour", "22 degrees Celsius".
    static func spokenMeasurement(_ value: Double, unit: Unit, context: PresentationContext) -> String {
        let rounded = abs(value) < 10 && value != value.rounded()
            ? decimalString(value, fractionDigits: 1, context: context)
            : decimalString(value.rounded(), fractionDigits: 0, context: context)
        let isSingular = abs(value - 1) < .ulpOfOne
        return rounded + " " + unit.spokenName(plural: !isSingular)
    }

    static func compactDuration(_ value: Double, unit: Unit) -> String {
        let seconds = (convert(value, from: unit, to: .second) ?? value).rounded()
        let total = Int(abs(seconds))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainder = total % 60
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        if minutes > 0 { return remainder > 0 ? "\(minutes)m \(remainder)s" : "\(minutes)m" }
        return "\(remainder)s"
    }

    // MARK: Dates

    static func formatDate(_ date: Date, token: FormatToken, context: PresentationContext) -> String {
        if token == .iso8601 { return iso8601(date, timeZone: context.resolvedTimeZone) }
        if token == .dateTimeRelative { return relative(date, from: context.evaluationTime) }

        let formatter = DateFormatter()
        formatter.locale = context.resolvedLocale
        formatter.timeZone = context.resolvedTimeZone

        switch token {
        case .dateShort:
            formatter.setLocalizedDateFormatFromTemplate("yMd")
        case .dateMedium:
            formatter.dateStyle = .medium
        case .timeShort:
            // Template "j" yields the locale's hour format without minutes when
            // they are zero-suppressed by the locale — "9 PM" in en-US.
            formatter.setLocalizedDateFormatFromTemplate("j")
        case .timeWithZone:
            formatter.setLocalizedDateFormatFromTemplate("jmmz")
        case .dateTimeShort:
            formatter.dateStyle = .short
            formatter.timeStyle = .short
        default:
            formatter.dateStyle = .short
            formatter.timeStyle = .short
        }
        return formatter.string(from: date)
    }

    static func iso8601(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
        return formatter.string(from: date)
    }

    /// Relative to `evaluationTime`, never to `Date()` — §8.2.
    static func relative(_ date: Date, from evaluationTime: Date) -> String {
        let delta = date.timeIntervalSince(evaluationTime)
        let magnitude = abs(delta)
        let suffix = delta < 0 ? " ago" : " from now"

        switch magnitude {
        case ..<60: return "now"
        case ..<3_600: return "\(Int(magnitude / 60))m" + suffix
        case ..<86_400: return "\(Int(magnitude / 3_600))h" + suffix
        default: return "\(Int(magnitude / 86_400))d" + suffix
        }
    }

    // MARK: Compass

    private static let compassPoints: [(abbreviation: String, full: String, degrees: Double)] = [
        ("N", "north", 0), ("NNE", "north-northeast", 22.5), ("NE", "northeast", 45),
        ("ENE", "east-northeast", 67.5), ("E", "east", 90), ("ESE", "east-southeast", 112.5),
        ("SE", "southeast", 135), ("SSE", "south-southeast", 157.5), ("S", "south", 180),
        ("SSW", "south-southwest", 202.5), ("SW", "southwest", 225), ("WSW", "west-southwest", 247.5),
        ("W", "west", 270), ("WNW", "west-northwest", 292.5), ("NW", "northwest", 315),
        ("NNW", "north-northwest", 337.5),
    ]

    /// Accepts either an abbreviation already in the data ("NW") or a numeric
    /// bearing in degrees.
    static func compassText(_ value: RMATPValue, full: Bool) -> String? {
        if let text = value.asString {
            guard !text.isEmpty else { return text }
            guard let point = compassPoints.first(where: { $0.abbreviation.caseInsensitiveCompare(text) == .orderedSame })
            else { return full ? nil : text }
            return full ? point.full : point.abbreviation
        }
        if let degrees = value.asDouble {
            let normalized = degrees.truncatingRemainder(dividingBy: 360)
            let positive = normalized < 0 ? normalized + 360 : normalized
            let index = Int((positive / 22.5).rounded()) % compassPoints.count
            let point = compassPoints[index]
            return full ? point.full : point.abbreviation
        }
        return nil
    }
}

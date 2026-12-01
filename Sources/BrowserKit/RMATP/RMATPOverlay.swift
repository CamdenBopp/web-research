// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPOverlay.swift
//  BrowserKit
//
//  RMATP §14: provider-authored metadata that enriches an inferred schema.
//
//  An overlay is not a competitor to mechanical inference — it is a better
//  manifest for the same protocol, and nothing the model has to learn changes.
//  Critically, the symbol table still owns addresses: an overlay attaches field
//  definitions to canonical paths and must never allocate, reassign, or reorder
//  addresses, because that would violate §2.7 the moment an overlay were added,
//  edited, or rolled back.
//

import Foundation

// MARK: - Overlay

public struct RMATPOverlay: Sendable {
    public let id: OverlayID
    public let version: Int
    public let match: Match
    public let primaryCollection: String?
    public let fields: [String: FieldDefinition]
    public let syntheticFields: [SyntheticField]

    public init(
        id: OverlayID,
        version: Int,
        match: Match,
        primaryCollection: String? = nil,
        fields: [String: FieldDefinition] = [:],
        syntheticFields: [SyntheticField] = []
    ) {
        self.id = id
        self.version = version
        self.match = match
        self.primaryCollection = primaryCollection
        self.fields = fields
        self.syntheticFields = syntheticFields
    }

    /// §14.3. An overlay MAY declare the binding key explicitly, which takes
    /// precedence over the runtime's default derivation (§4.3).
    public struct Match: Sendable {
        public var host: String?
        public var pathPattern: String?
        public var explicitKey: String?

        public init(host: String? = nil, pathPattern: String? = nil, explicitKey: String? = nil) {
            self.host = host
            self.pathPattern = pathPattern
            self.explicitKey = explicitKey
        }

        func matches(_ key: BindingKey) -> Bool {
            if let explicitKey {
                if case .explicit(let candidate) = key { return candidate == explicitKey }
                return false
            }
            guard case .http(_, let candidateHost, let candidatePath) = key else { return false }
            if let host, host.lowercased() != candidateHost { return false }
            if let pathPattern, !Self.glob(pattern: pathPattern, matches: candidatePath) { return false }
            return true
        }

        /// `*` matches one path segment. The overlay's pattern is written
        /// against the *normalized* path, so `/gridpoints/*/*/forecast/hourly`
        /// matches every grid point.
        static func glob(pattern: String, matches path: String) -> Bool {
            let patternParts = pattern.split(separator: "/", omittingEmptySubsequences: true)
            let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
            guard patternParts.count == pathParts.count else { return false }
            return zip(patternParts, pathParts).allSatisfy { $0 == "*" || $0 == $1 }
        }
    }

    /// §14.2: everything an overlay may do, and nothing that touches addresses.
    public struct FieldDefinition: Sendable {
        public enum Visibility: String, Sendable {
            case visible
            /// Advisory to the listing only — the field keeps its address and
            /// may remain filterable (§14.4).
            case hidden
            case collapsed
        }

        public var visibility: Visibility = .visible
        public var semanticType: SemanticType?
        public var canonicalUnit: Unit?
        public var description: String?
        public var enumMeanings: [String: String]?
        public var supportedUnits: [Unit]?
        public var supportedFormats: [FormatToken]?
        /// Excluded from samples and from model-visible observations (§16).
        public var sensitive: Bool = false

        public init(
            visibility: Visibility = .visible,
            semanticType: SemanticType? = nil,
            canonicalUnit: Unit? = nil,
            description: String? = nil,
            enumMeanings: [String: String]? = nil,
            supportedUnits: [Unit]? = nil,
            supportedFormats: [FormatToken]? = nil,
            sensitive: Bool = false
        ) {
            self.visibility = visibility
            self.semanticType = semanticType
            self.canonicalUnit = canonicalUnit
            self.description = description
            self.enumMeanings = enumMeanings
            self.supportedUnits = supportedUnits
            self.supportedFormats = supportedFormats
            self.sensitive = sensitive
        }

        func apply(to symbol: inout FieldSymbol) {
            symbol.hidden = visibility == .hidden
            symbol.collapsed = visibility == .collapsed
            if let semanticType {
                symbol.schema.semanticType = semanticType
                symbol.schema.canonicalUnit = canonicalUnit ?? symbol.schema.canonicalUnit
                    ?? semanticType.defaultCanonicalUnit
            }
            if let canonicalUnit { symbol.schema.canonicalUnit = canonicalUnit }
            if let description { symbol.schema.description = description }
            if let enumMeanings { symbol.schema.enumMeanings = enumMeanings }
            if let supportedUnits { symbol.schema.unitOverride = supportedUnits }
            if let supportedFormats { symbol.schema.formatOverride = supportedFormats }
            if sensitive { symbol.schema.sensitive = true }
        }
    }

    /// §14.5: fields that do not exist in the payload. This is the sanctioned
    /// way to push provider-specific preprocessing out of the model's request
    /// and into the runtime. Synthetic fields draw addresses from the same
    /// symbol table and are marked `origin: overlay`.
    public struct SyntheticField: Sendable {
        public var path: String
        public var collectionPath: String?
        public var semanticType: SemanticType?
        public var canonicalUnit: Unit?
        public var description: String?
        public var types: Set<PrimitiveType>
        public var derivation: SyntheticDerivation?

        public init(
            path: String,
            collectionPath: String? = nil,
            semanticType: SemanticType? = nil,
            canonicalUnit: Unit? = nil,
            description: String? = nil,
            types: Set<PrimitiveType> = [.number],
            derivation: SyntheticDerivation? = nil
        ) {
            self.path = path
            self.collectionPath = collectionPath
            self.semanticType = semanticType
            self.canonicalUnit = canonicalUnit
            self.description = description
            self.types = types
            self.derivation = derivation
        }
    }
}

// MARK: - Registry

/// Overlays available to the runtime, matched against a resource's binding key.
public struct RMATPOverlayRegistry: Sendable {
    public private(set) var overlays: [RMATPOverlay]

    public init(overlays: [RMATPOverlay] = RMATPOverlayRegistry.builtIn) {
        self.overlays = overlays
    }

    public mutating func register(_ overlay: RMATPOverlay) {
        overlays.removeAll { $0.id == overlay.id }
        overlays.append(overlay)
    }

    /// §14.3: an overlay's `match` declares the binding key explicitly and
    /// takes precedence over the runtime's default derivation (§4.3).
    ///
    /// This is how `/gridpoints/ILN/85,71/...` and `/gridpoints/PBZ/40,60/...`
    /// come to share a symbol table: default normalization wildcards the
    /// coordinate pair but has no way to know the office code is data too, and
    /// the overlay says so. Without this the second grid point mints its own
    /// namespace and no cache ever hits.
    func normalizedBindingKey(for key: BindingKey) -> BindingKey {
        guard let overlay = overlay(for: key),
              let pattern = overlay.match.pathPattern,
              case .http(let scheme, let host, _) = key
        else { return key }
        return .http(scheme: scheme, host: host, pathPattern: pattern)
    }

    func overlay(for key: BindingKey) -> RMATPOverlay? {
        // Most specific wins: an overlay naming a path pattern beats a
        // host-only one.
        overlays
            .filter { $0.match.matches(key) }
            .max { lhs, rhs in specificity(lhs.match) < specificity(rhs.match) }
    }

    private func specificity(_ match: RMATPOverlay.Match) -> Int {
        var score = 0
        if match.explicitKey != nil { score += 4 }
        if match.host != nil { score += 1 }
        if let pattern = match.pathPattern {
            score += 2 + pattern.split(separator: "/").filter { $0 != "*" }.count
        }
        return score
    }

    /// Ships with the weather.gov overlay the specification uses as its worked
    /// example. Mechanical inference cannot know that `temperature` is reported
    /// in Fahrenheit while `dewpoint.value` is Celsius — that is exactly the
    /// kind of fact an overlay exists to carry.
    public static let builtIn: [RMATPOverlay] = [weatherGovHourly]

    static let weatherGovHourly = RMATPOverlay(
        id: OverlayID("ov_weather_gov_hourly"),
        version: 3,
        match: .init(host: "api.weather.gov", pathPattern: "/gridpoints/*/*/forecast/hourly"),
        primaryCollection: "properties.periods[]",
        fields: [
            "properties.\"@context\"": .init(visibility: .hidden),
            "properties.forecastGenerator": .init(visibility: .hidden),
            "properties.units": .init(visibility: .hidden),
            "properties.geometry": .init(visibility: .collapsed),
            "properties.periods[].temperature": .init(
                semanticType: .temperature,
                canonicalUnit: .fahrenheit,
                description: "Forecast ambient air temperature"
            ),
            "properties.periods[].dewpoint.value": .init(
                semanticType: .temperature,
                canonicalUnit: .celsius,
                description: "Dew point"
            ),
            "properties.periods[].probabilityOfPrecipitation.value": .init(
                semanticType: .percentage,
                description: "Chance of measurable precipitation"
            ),
            "properties.periods[].relativeHumidity.value": .init(
                semanticType: .percentage,
                description: "Relative humidity"
            ),
            "properties.periods[].windDirection": .init(
                semanticType: .bearing,
                description: "Wind direction",
                enumMeanings: [
                    "N": "north", "NNE": "north-northeast", "NE": "northeast", "ENE": "east-northeast",
                    "E": "east", "ESE": "east-southeast", "SE": "southeast", "SSE": "south-southeast",
                    "S": "south", "SSW": "south-southwest", "SW": "southwest", "WSW": "west-southwest",
                    "W": "west", "WNW": "west-northwest", "NW": "northwest", "NNW": "north-northwest",
                ]
            ),
            "properties.periods[].windSpeed": .init(
                semanticType: .speed,
                description: "Sustained wind speed as reported text (e.g. \"5 mph\")"
            ),
            "properties.periods[].startTime": .init(
                semanticType: .timestamp,
                description: "Start of the forecast hour"
            ),
            "properties.periods[].shortForecast": .init(
                semanticType: .plainText,
                description: "One-line sky condition summary"
            ),
        ]
    )
}

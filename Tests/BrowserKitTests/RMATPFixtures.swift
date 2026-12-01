// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPFixtures.swift
//  BrowserKitTests
//
//  The resource corpus of §18.3, plus helpers for driving the runtime with a
//  pinned evaluation time so every assertion is reproducible.
//

import Foundation
@testable import BrowserKit

enum RMATPFixtures {

    /// The specification's worked example: an hourly forecast whose periods
    /// carry a mix of scalars, nested `{value:}` objects, an absent field, an
    /// enum with empties, and high-cardinality text.
    static func weather(
        periods: Int = 12,
        includePrecipitation: Bool = false,
        startHour: Int = 21
    ) -> String {
        var rows: [String] = []
        let conditions = ["Mostly Clear", "Chance Showers", "Patchy Fog", "Sunny"]
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]

        for index in 0..<periods {
            let hour = (startHour + index) % 24
            let day = 25 + (startHour + index) / 24
            let temperature = 84 - index
            var fields: [String] = []
            fields.append("\"number\": \(index + 1)")
            fields.append("\"startTime\": \"2026-07-\(String(format: "%02d", day))T\(String(format: "%02d", hour)):00:00-04:00\"")
            fields.append("\"isDaytime\": \(hour >= 7 && hour < 20)")
            fields.append("\"temperature\": \(temperature)")
            fields.append("\"temperatureUnit\": \"F\"")
            fields.append("\"dewpoint\": {\"unitCode\": \"wmoUnit:degC\", \"value\": \(15 + index % 4)}")
            if includePrecipitation {
                fields.append("\"probabilityOfPrecipitation\": {\"unitCode\": \"wmoUnit:percent\", \"value\": \(index * 5)}")
            }
            // Empty direction on some rows: the observation must report it.
            fields.append("\"windDirection\": \"\(index % 5 == 0 ? "" : directions[index % directions.count])\"")
            fields.append("\"windSpeed\": \"\(index) mph\"")
            fields.append("\"shortForecast\": \"\(conditions[index % conditions.count])\"")
            rows.append("{" + fields.joined(separator: ", ") + "}")
        }

        return """
        {
          "@context": ["https://geojson.org/geojson-ld/geojson-context.jsonld"],
          "type": "Feature",
          "geometry": {"type": "Polygon", "coordinates": [[[-84.5, 39.1]]]},
          "properties": {
            "units": "us",
            "forecastGenerator": "HourlyForecastGenerator",
            "generatedAt": "2026-07-25T21:00:00+00:00",
            "periods": [\(rows.joined(separator: ", "))]
          }
        }
        """
    }

    /// A wide SQL-style table (§18.3): the manifest must carry a complete name
    /// index for all of them while bounding rich metadata.
    static func wideTable(columns: Int, rows: Int = 3) -> String {
        var records: [String] = []
        for row in 0..<rows {
            var fields: [String] = []
            for column in 0..<columns {
                fields.append("\"column_\(column)\": \(row * 100 + column)")
            }
            fields.append("\"customer_billingAddress_postalCode\": \"45202\"")
            fields.append("\"customer_accountBalance\": \(row * 17)")
            records.append("{" + fields.joined(separator: ", ") + "}")
        }
        return "{\"rows\": [\(records.joined(separator: ", "))]}"
    }

    /// Map-shaped object with data-like keys (§5.5).
    static func mapShaped(stations: Int = 12) -> String {
        var entries: [String] = []
        for index in 0..<stations {
            let id = String(format: "%05d", 10_000 + index)
            entries.append("\"\(id)\": {\"temperature\": \(10 + index), \"name\": \"Station \(index)\"}")
        }
        return "{\"observations\": {\(entries.joined(separator: ", "))}}"
    }

    /// Irregular array: elements disagree on which keys are present, and one
    /// field is an object in some rows and a scalar in others.
    static let irregular = """
    {"items": [
      {"id": 1, "name": "a", "detail": {"value": 3}},
      {"id": 2, "detail": "plain"},
      {"id": 3, "name": "c", "extra": true, "detail": {"value": null}}
    ]}
    """

    static let allNull = """
    {"rows": [{"measure": null}, {"measure": null}, {"measure": null}]}
    """

    // MARK: Harness

    /// A fixed instant so time-relative predicates and relative formats are
    /// reproducible — §8.2 exists precisely so tests can pin this.
    static let evaluationTime = RMATPTemporal.parse("2026-07-25T21:04:11-04:00")!

    static func context(
        unitSystem: UnitSystem = .canonical,
        timeZone: String = "America/New_York",
        locale: String = "en-US"
    ) -> PresentationContext {
        PresentationContext(
            locale: locale,
            timeZone: timeZone,
            unitSystem: unitSystem,
            evaluationTime: evaluationTime
        )
    }

    static func weatherURL(office: String = "ILN", grid: String = "85,71") -> URL {
        URL(string: "https://api.weather.gov/gridpoints/\(office)/\(grid)/forecast/hourly")!
    }

    /// Ingests a JSON string, returning the runtime result. Each call gets a
    /// distinct fetch time so resource ids stay unique within a test.
    @discardableResult
    static func ingest(
        _ json: String,
        into runtime: RMATPRuntime,
        url: URL = URL(string: "https://example.com/data.json")!,
        fetchedAt: Date? = nil,
        context: PresentationContext? = nil
    ) async throws -> RMATPRuntime.IngestResult {
        try await runtime.ingest(
            data: Data(json.utf8),
            kind: .json,
            bindingKey: .http(for: url),
            sourceURL: url,
            presentationContext: context ?? self.context(),
            fetchedAt: fetchedAt ?? evaluationTime
        )
    }

    /// A runtime with no overlays, for testing mechanical inference alone.
    static func bareRuntime() -> RMATPRuntime {
        RMATPRuntime(capabilities: .core, overlays: RMATPOverlayRegistry(overlays: []))
    }
}

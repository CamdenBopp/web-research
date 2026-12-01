// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPToolTests.swift
//  BrowserKitTests
//
//  The value codec, canonical-path round-tripping, and the model-facing tool
//  bridge — decoding a projection request out of tool-call arguments and
//  turning unrecognised tokens into corrective payloads rather than guesses.
//

import XCTest
@testable import BrowserKit

final class RMATPCodecTests: XCTestCase {

    // MARK: - JSON

    func testParsesScalarsWithoutConflatingBooleansAndNumbers() throws {
        let value = try RMATPJSON.parse(#"{"flag": true, "one": 1, "ratio": 1.5, "nothing": null}"#)
        let object = try XCTUnwrap(value.asObject)
        XCTAssertEqual(object["flag"], .bool(true))
        XCTAssertEqual(object["one"], .integer(1))
        XCTAssertEqual(object["ratio"], .double(1.5))
        XCTAssertEqual(object["nothing"], .null)
    }

    /// Address allocation walks the document in order, so key order must
    /// survive parsing — otherwise a fresh namespace allocates differently on
    /// every run and §18.5 fails.
    func testPreservesKeyOrder() throws {
        let value = try RMATPJSON.parse(#"{"zebra": 1, "apple": 2, "mango": 3}"#)
        XCTAssertEqual(value.asObject?.keys, ["zebra", "apple", "mango"])
    }

    func testParsesEscapesAndSurrogatePairs() throws {
        let value = try RMATPJSON.parse(#"{"text": "line\nbreak \"quoted\" é 😀"}"#)
        XCTAssertEqual(value.asObject?["text"]?.asString, "line\nbreak \"quoted\" é 😀")
    }

    func testRoundTripsThroughEncoding() throws {
        let source = #"{"a":[1,2.5,"x",null,true],"b":{"c":{}},"d":[]}"#
        let value = try RMATPJSON.parse(source)
        XCTAssertEqual(RMATPJSON.encode(value), source)
    }

    func testRejectsMalformedInput() {
        XCTAssertThrowsError(try RMATPJSON.parse("{"))
        XCTAssertThrowsError(try RMATPJSON.parse("{\"a\": }"))
        XCTAssertThrowsError(try RMATPJSON.parse("{} trailing"))
    }

    func testBoundsNestingDepth() {
        let deep = String(repeating: "[", count: RMATPJSON.maxParseDepth + 5)
            + String(repeating: "]", count: RMATPJSON.maxParseDepth + 5)
        XCTAssertThrowsError(try RMATPJSON.parse(deep))
    }

    // MARK: - Delimited text

    func testCSVBecomesAnAddressableCollection() {
        let value = RMATPDelimitedText.parse("""
        name,score,note
        alpha,10,"has, comma"
        beta,20,plain
        """)
        let rows = try? XCTUnwrap(value.asObject?["rows"]?.asArray)
        XCTAssertEqual(rows?.count, 2)
        XCTAssertEqual(rows?.first?.asObject?["score"], .integer(10))
        XCTAssertEqual(rows?.first?.asObject?["note"], .string("has, comma"))
    }

    /// Zip codes and phone numbers are not numbers. Silently making them
    /// numeric would corrupt them before the model ever sees the manifest.
    func testLeadingZeroValuesStayStrings() {
        XCTAssertEqual(RMATPDelimitedText.scalar(from: "01234"), .string("01234"))
        XCTAssertEqual(RMATPDelimitedText.scalar(from: "+15551234"), .string("+15551234"))
        XCTAssertEqual(RMATPDelimitedText.scalar(from: "42"), .integer(42))
        XCTAssertEqual(RMATPDelimitedText.scalar(from: "4.5"), .double(4.5))
    }

    func testDuplicateColumnNamesAreDisambiguatedRatherThanDropped() {
        let value = RMATPDelimitedText.parse("id,id\n1,2")
        let row = value.asObject?["rows"]?.asArray?.first?.asObject
        XCTAssertEqual(row?.keys, ["id", "id_2"])
    }

    // MARK: - Canonical paths (§4.4)

    func testPathRoundTripsIncludingQuotingAndSyntheticKeys() throws {
        let cases = [
            "properties.periods[].temperature",
            "properties.periods[].dewpoint.value",
            "observations[].$key",
            "properties.@context",
            #"weird."has.dot".value"#,
        ]
        for text in cases {
            let path = try CanonicalPath(parsing: text)
            XCTAssertEqual(path.description, text, "round trip failed for \(text)")
        }
    }

    /// Equality is byte-identical segments: normalizing case would merge two
    /// distinct fields onto one address, which is the §2.7 violation.
    func testPathEqualityIsCaseSensitive() throws {
        let lower = try CanonicalPath(parsing: "rows[].temp")
        let upper = try CanonicalPath(parsing: "rows[].Temp")
        XCTAssertNotEqual(lower, upper)
    }

    func testRejectsMalformedPaths() {
        XCTAssertThrowsError(try CanonicalPath(parsing: ""))
        XCTAssertThrowsError(try CanonicalPath(parsing: "trailing."))
    }

    // MARK: - Namespace derivation (§4.3)

    func testPathPatternNormalizationWildcardsVolatileSegments() {
        let cases: [(String, String)] = [
            ("12345", "*"),
            ("85,71", "*"),
            ("2026-07-25", "*"),
            ("550e8400-e29b-41d4-a716-446655440000", "*"),
            ("forecast", "forecast"),
            ("hourly", "hourly"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(BindingKey.normalizeSegment(Substring(input)), expected, "for \(input)")
        }
    }

    func testQueryParametersAreExcludedUnlessDeclaredSignificant() {
        let url = URL(string: "https://api.example.com/data?token=abc&units=metric")!
        let ignored = BindingKey.http(for: url)
        let significant = BindingKey.http(for: url, significantQueryItems: ["units"])
        XCTAssertNotEqual(ignored.namespaceID, significant.namespaceID)

        let other = URL(string: "https://api.example.com/data?token=xyz&units=metric")!
        XCTAssertEqual(
            BindingKey.http(for: other, significantQueryItems: ["units"]).namespaceID,
            significant.namespaceID,
            "a non-significant parameter must not split the namespace")
    }

    /// Swift's `Hasher` is seeded per process; namespace ids must not be.
    func testNamespaceIdentityIsStableAcrossCalls() {
        let url = URL(string: "https://api.example.com/v1/things/42")!
        XCTAssertEqual(BindingKey.http(for: url).namespaceID, BindingKey.http(for: url).namespaceID)
    }
}

final class RMATPToolBridgeTests: XCTestCase {

    private func scope() async throws -> (RMATPRuntime, RMATPRuntime.IngestResult, Address) {
        let runtime = RMATPRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(periods: 24), into: runtime, url: RMATPFixtures.weatherURL())
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        return (runtime, ingested, collection)
    }

    private func arguments(_ json: String) throws -> RMATPObject {
        try XCTUnwrap(RMATPJSON.parse(json).asObject)
    }

    /// The request form of §10.2, written the way a model would emit it.
    func testDecodesTheSpecifiedRequestForm() async throws {
        let (runtime, ingested, collection) = try await scope()
        let namespace = ingested.namespace
        let startTime = await runtime.address(for: "properties.periods[].startTime", in: namespace)!
        let temperature = await runtime.address(for: "properties.periods[].temperature", in: namespace)!
        let direction = await runtime.address(for: "properties.periods[].windDirection", in: namespace)!

        let result = try await runtime.projectFromToolArguments(
            arguments("""
            {
              "collection": \(collection),
              "filter": {"all": [{"operation": "atOrAfterEvaluationTime", "field": \(startTime)}]},
              "sort": [{"field": \(temperature), "direction": "descending"}],
              "window": {"offset": 0, "count": 3},
              "fields": {
                "time": {"address": \(startTime), "format": "time.short"},
                "temperature": {"address": \(temperature), "unit": "celsius", "format": "number.integer"},
                "wind": {"address": \(direction), "rendering": {"visual": "direction.abbreviated", "spoken": "direction.full"}}
              },
              "aggregate": {"scope": "filtered", "values": {"low": {"operation": "min", "field": \(temperature)}}}
            }
            """),
            resource: ingested.resource,
            defaultContext: RMATPFixtures.context()
        )

        XCTAssertEqual(result.rows.count, 3)
        // Column order follows the order the model wrote the fields in.
        XCTAssertEqual(result.rows.first?.asObject?.keys, ["time", "temperature", "wind"])
        XCTAssertNotNil(result.rows.first?.asObject?["wind"]?.asObject?["accessibilityValue"])
        XCTAssertEqual(result.aggregates.first?.alias, "low")
    }

    /// Shorthand costs a small model far less than the object form and means
    /// exactly the same thing.
    func testAcceptsAddressShorthandForFields() async throws {
        let (runtime, ingested, collection) = try await scope()
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        let result = try await runtime.projectFromToolArguments(
            arguments(#"{"collection": \#(collection), "fields": {"t": \#(temperature)}, "window": {"first": 2}}"#),
            resource: ingested.resource,
            defaultContext: RMATPFixtures.context()
        )
        XCTAssertEqual(result.rows.count, 2)
        XCTAssertEqual(result.rows.first?.asObject?["t"], .integer(84))
    }

    /// A format name the model invented is not coerced or ignored — it becomes
    /// an error carrying the field's advertised list, so the repair is one turn.
    func testInventedFormatNameIsRejectedWithAlternatives() async throws {
        let (runtime, ingested, collection) = try await scope()
        let startTime = await runtime.address(
            for: "properties.periods[].startTime", in: ingested.namespace)!

        do {
            _ = try await runtime.projectFromToolArguments(
                arguments("""
                {"collection": \(collection),
                 "fields": {"time": {"address": \(startTime), "format": "time-friendly"}}}
                """),
                resource: ingested.resource,
                defaultContext: RMATPFixtures.context()
            )
            XCTFail("expected unsupportedFormat")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "unsupportedFormat")
            let payload = RMATPJSON.encode(error.jsonValue)
            XCTAssertTrue(payload.contains("time-friendly"))
            XCTAssertTrue(payload.contains("time.short"), "must advertise the alternatives: \(payload)")
        }
    }

    func testInventedPredicateNameIsRejectedWithAlternatives() async throws {
        let (runtime, ingested, collection) = try await scope()
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        do {
            _ = try await runtime.projectFromToolArguments(
                arguments("""
                {"collection": \(collection),
                 "filter": {"operation": "isKindaBigger", "field": \(temperature), "value": 70},
                 "fields": {"t": \(temperature)}}
                """),
                resource: ingested.resource,
                defaultContext: RMATPFixtures.context()
            )
            XCTFail("expected unsupportedPredicate")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "unsupportedPredicate")
            XCTAssertTrue(RMATPJSON.encode(error.jsonValue).contains("greaterThan"))
        }
    }

    /// The presentation context the caller supplies fills in whatever the model
    /// left unset, and the effective result is echoed either way.
    func testCallerContextFillsGapsAndIsEchoed() async throws {
        let (runtime, ingested, collection) = try await scope()
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        let result = try await runtime.projectFromToolArguments(
            arguments("""
            {"collection": \(collection), "fields": {"t": \(temperature)},
             "presentationContext": {"unitSystem": "metric"}}
            """),
            resource: ingested.resource,
            defaultContext: RMATPFixtures.context(timeZone: "America/Chicago", locale: "en-GB")
        )

        XCTAssertEqual(result.effectivePresentationContext.unitSystem, .metric)
        XCTAssertEqual(result.effectivePresentationContext.timeZone, "America/Chicago")
        XCTAssertEqual(result.effectivePresentationContext.locale, "en-GB")
        XCTAssertEqual(result.effectivePresentationContext.evaluationTime, RMATPFixtures.evaluationTime)
    }

    /// A unit system preference converts every unit-bearing field without the
    /// model naming a unit per field.
    func testUnitSystemPreferenceConvertsUnitBearingFields() async throws {
        let (runtime, ingested, collection) = try await scope()
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        let metric = try await runtime.projectFromToolArguments(
            arguments("""
            {"collection": \(collection), "window": {"first": 1},
             "fields": {"t": {"address": \(temperature), "format": "number.integer"}},
             "presentationContext": {"unitSystem": "metric"}}
            """),
            resource: ingested.resource,
            defaultContext: RMATPFixtures.context()
        )
        // 84°F canonical becomes 29°C.
        XCTAssertEqual(metric.rows.first?.asObject?["t"], .string("29"))
    }

    // MARK: - Rendering

    func testManifestMessageCarriesAddressesButNotThePayload() async throws {
        let (_, ingested, _) = try await scope()
        let message = RMATPToolRendering.manifestMessage(
            ingested.manifest, sourceURL: RMATPFixtures.weatherURL())

        XCTAssertTrue(message.contains("project_data"))
        XCTAssertTrue(message.contains(ingested.resource.rawValue))
        XCTAssertTrue(message.contains("startTime"))
        // Values from the payload must not leak into the manifest text.
        XCTAssertFalse(message.contains("HourlyForecastGenerator"))
    }

    func testResultMessageStatesHowManyRowsWereWithheld() async throws {
        let (runtime, ingested, collection) = try await scope()
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        let result = try await runtime.projectFromToolArguments(
            arguments(#"{"collection": \#(collection), "fields": {"t": \#(temperature)}, "window": {"first": 2}}"#),
            resource: ingested.resource,
            defaultContext: RMATPFixtures.context()
        )
        let message = RMATPToolRendering.resultMessage(result)
        // "12 of 34 matching hours" rather than implying it saw everything.
        XCTAssertTrue(message.contains("Showing 2 of 24 matching rows"), message)
    }

    // MARK: - Tool-call argument preservation

    /// A projection request is a nested object; stringifying arguments would
    /// make it unparseable, and dropping key order would scramble the output
    /// columns.
    func testToolCallPreservesNestedArgumentsAndOrder() throws {
        let line = """
        {"message": {"tool_calls": [{"function": {"name": "project_data", "arguments": \
        {"collection": 12, "fields": {"time": 17, "temp": 21}}}}]}}
        """
        let ordered = try RMATPJSON.parse(line).asObject?["message"]?.asObject?["tool_calls"]?.asArray?.first
        let foundation = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let message = try XCTUnwrap(foundation["message"] as? [String: Any])
        let rawCall = try XCTUnwrap((message["tool_calls"] as? [[String: Any]])?.first)

        let call = try XCTUnwrap(OllamaToolCall(json: rawCall, ordered: ordered))
        XCTAssertEqual(call.function.name, "project_data")
        XCTAssertEqual(call.function.argumentValues["collection"], .integer(12))
        XCTAssertEqual(call.function.argumentValues["fields"]?.asObject?.keys, ["time", "temp"])
        // Scalars remain available through the flat accessor the older tools use.
        XCTAssertEqual(call.function.arguments["collection"], "12")
    }

    /// Some models send the whole argument object as a JSON string.
    func testToolCallParsesStringEncodedArguments() throws {
        let rawCall: [String: Any] = [
            "function": ["name": "search_fields", "arguments": #"{"query": "temperature", "limit": 5}"#]
        ]
        let call = try XCTUnwrap(OllamaToolCall(json: rawCall))
        XCTAssertEqual(call.function.argumentValues["query"], .string("temperature"))
        XCTAssertEqual(call.function.arguments["limit"], "5")
    }

    // MARK: - Content detection

    func testStructuredKindDetection() {
        XCTAssertEqual(
            RMATPResourceKind.detect(mimeType: "application/geo+json", url: nil, sniff: Data()), .json)
        XCTAssertEqual(
            RMATPResourceKind.detect(mimeType: "text/csv", url: nil, sniff: Data()), .csv)
        // JSON served as text/plain is common enough that sniffing is required.
        XCTAssertEqual(
            RMATPResourceKind.detect(mimeType: "text/plain", url: nil, sniff: Data("  {\"a\":1}".utf8)), .json)
        // An HTML article is not a table, and pretending otherwise helps nobody.
        XCTAssertNil(
            RMATPResourceKind.detect(mimeType: "text/html", url: nil, sniff: Data("<html>".utf8)))
    }
}

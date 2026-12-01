// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPProjectionTests.swift
//  BrowserKitTests
//
//  §10 (the projection request), §11 (execution order), §12 (formatting, units,
//  accessibility) and §13 (results and corrective errors).
//
//  The execution-order cases are the ones that previously diverged between
//  implementations: sorting after filtering, windowing after sorting, and
//  aggregates pinned to a declared scope.
//

import XCTest
@testable import BrowserKit

final class RMATPProjectionTests: XCTestCase {

    // MARK: - Harness

    /// A small table with deliberate ties, nulls, and a wide value range.
    private static let table = """
    {"rows": [
      {"name": "a", "score": 30, "group": "x", "when": "2026-07-25T20:00:00-04:00"},
      {"name": "b", "score": 10, "group": "y", "when": "2026-07-25T21:00:00-04:00"},
      {"name": "c", "score": 30, "group": "x", "when": "2026-07-25T22:00:00-04:00"},
      {"name": "d", "score": 20, "group": "y", "when": "2026-07-25T23:00:00-04:00"},
      {"name": "e", "score": null, "group": "x", "when": "2026-07-26T00:00:00-04:00"}
    ]}
    """

    private struct Scope {
        let runtime: RMATPRuntime
        let resource: ResourceID
        let collection: Address
        let name: Address
        let score: Address
        let group: Address
        let when: Address
    }

    private func makeScope() async throws -> Scope {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(Self.table, into: runtime)
        let namespace = ingested.namespace
        return Scope(
            runtime: runtime,
            resource: ingested.resource,
            collection: await runtime.primaryCollection(of: ingested.resource)!,
            name: await runtime.address(for: "rows[].name", in: namespace)!,
            score: await runtime.address(for: "rows[].score", in: namespace)!,
            group: await runtime.address(for: "rows[].group", in: namespace)!,
            when: await runtime.address(for: "rows[].when", in: namespace)!
        )
    }

    private func request(_ scope: Scope, context: PresentationContext = RMATPFixtures.context()) -> ProjectionRequest {
        var request = ProjectionRequest(resource: scope.resource, presentationContext: context)
        request.collection = scope.collection
        request.fields = [("name", FieldSelection(source: .address(scope.name)))]
        return request
    }

    private func names(_ result: ProjectionResult) -> [String] {
        result.rows.compactMap { $0.asObject?["name"]?.asString }
    }

    /// Current ICU puts a narrow no-break space before AM/PM. That is correct
    /// locale output, so the runtime keeps it; the assertions compare with
    /// ordinary spaces to stay readable.
    private func normalizedSpaces(_ text: String?) -> String? {
        text?
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    // MARK: - Execution order (§11.1)

    func testSortHappensAfterFilter() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.filter = .leaf(operation: .equals, field: .address(scope.group), value: .string("x"))
        request.sort = [SortKey(field: .address(scope.score), direction: .descending)]

        let result = try await scope.runtime.project(request)
        // Only group x survives; ordering is over the survivors, not the table.
        XCTAssertEqual(names(result), ["a", "c", "e"])
        XCTAssertEqual(result.meta.matchedRows, 3)
    }

    func testWindowHappensAfterSort() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.sort = [SortKey(field: .address(scope.score), direction: .ascending,
                                nullOrdering: .nullsLast)]
        request.selector = .offsetCount(offset: 0, count: 2)

        let result = try await scope.runtime.project(request)
        // Ascending by score: b(10), d(20) — not the first two source rows.
        XCTAssertEqual(names(result), ["b", "d"])
        XCTAssertEqual(result.meta.returnedRows, 2)
        XCTAssertEqual(result.meta.matchedRows, 5, "matchedRows must describe the filter, not the window")
    }

    /// §11.3: rows comparing equal on all sort keys retain source order.
    /// Without this, offset/count pagination over a sorted result is not
    /// well defined.
    func testSortIsStable() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.sort = [SortKey(field: .address(scope.score), direction: .descending)]

        let result = try await scope.runtime.project(request)
        // a and c tie at 30 and must stay in source order.
        XCTAssertEqual(Array(names(result).prefix(2)), ["a", "c"])

        // Paging the same sort must not repeat or skip a tied row.
        var page = request
        page.selector = .offsetCount(offset: 0, count: 2)
        var next = request
        next.selector = .offsetCount(offset: 2, count: 2)
        let firstPage = names(try await scope.runtime.project(page))
        let secondPage = names(try await scope.runtime.project(next))
        XCTAssertTrue(Set(firstPage).isDisjoint(with: Set(secondPage)))
    }

    func testNullOrderingDefaultsToNullsLastDescendingAndFirstAscending() async throws {
        let scope = try await makeScope()

        var descending = request(scope)
        descending.sort = [SortKey(field: .address(scope.score), direction: .descending)]
        let descendingNames = names(try await scope.runtime.project(descending))
        XCTAssertEqual(descendingNames.last, "e")

        var ascending = request(scope)
        ascending.sort = [SortKey(field: .address(scope.score), direction: .ascending)]
        let ascendingNames = names(try await scope.runtime.project(ascending))
        XCTAssertEqual(ascendingNames.first, "e")
    }

    // MARK: - Aggregates (§10.5)

    /// The three scopes give three different numbers, which is exactly why the
    /// scope must be explicit.
    func testAggregateScopesAreDistinct() async throws {
        let scope = try await makeScope()

        func total(_ aggregateScope: AggregateScope) async throws -> RMATPValue {
            var request = self.request(scope)
            request.filter = .leaf(operation: .equals, field: .address(scope.group), value: .string("x"))
            request.sort = [SortKey(field: .address(scope.score), direction: .ascending,
                                    nullOrdering: .nullsLast)]
            request.selector = .offsetCount(offset: 0, count: 1)
            request.aggregate = AggregateSection(scope: aggregateScope, values: [
                ("total", AggregateSpec(operation: .sum, field: .address(scope.score))),
            ])
            let result = try await scope.runtime.project(request)
            return result.aggregates.first(where: { $0.alias == "total" })?.value ?? .null
        }

        let collectionTotal = try await total(.collection)
        let filteredTotal = try await total(.filtered)
        let windowedTotal = try await total(.windowed)

        // collection: every row (30+10+30+20) = 90
        XCTAssertEqual(collectionTotal, .integer(90))
        // filtered: group x only (30+30) = 60 — the default, matching intent
        XCTAssertEqual(filteredTotal, .integer(60))
        // windowed: only the single row the window returned = 30
        XCTAssertEqual(windowedTotal, .integer(30))
    }

    func testAggregateScopeDefaultsToFiltered() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.filter = .leaf(operation: .equals, field: .address(scope.group), value: .string("y"))
        request.aggregate = AggregateSection(values: [
            ("count", AggregateSpec(operation: .count)),
        ])
        let result = try await scope.runtime.project(request)
        XCTAssertEqual(result.aggregates.first?.value, .integer(2))
    }

    func testAggregatesCoverTheAdvertisedSet() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.aggregate = AggregateSection(scope: .collection, values: [
            ("min", AggregateSpec(operation: .min, field: .address(scope.score))),
            ("max", AggregateSpec(operation: .max, field: .address(scope.score))),
            ("avg", AggregateSpec(operation: .average, field: .address(scope.score))),
            ("distinct", AggregateSpec(operation: .distinctCount, field: .address(scope.group))),
            ("mode", AggregateSpec(operation: .modeValue, field: .address(scope.group))),
        ])
        let result = try await scope.runtime.project(request)
        let values = Dictionary(uniqueKeysWithValues: result.aggregates.map { ($0.alias, $0.value) })

        XCTAssertEqual(values["min"], .integer(10))
        XCTAssertEqual(values["max"], .integer(30))
        XCTAssertEqual(values["avg"], .double(22.5))
        XCTAssertEqual(values["distinct"], .integer(2))
        XCTAssertEqual(values["mode"], .string("x"))
    }

    // MARK: - Predicates (§10.3)

    /// Boolean structure is explicit; implicit AND-of-list cannot express
    /// disjunction and is prohibited.
    func testExplicitBooleanStructure() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.filter = .all([
            .any([
                .leaf(operation: .equals, field: .address(scope.name), value: .string("a")),
                .leaf(operation: .equals, field: .address(scope.name), value: .string("d")),
            ]),
            .not(.leaf(operation: .equals, field: .address(scope.group), value: .string("x"))),
        ])
        let matched = names(try await scope.runtime.project(request))
        XCTAssertEqual(matched, ["d"])
    }

    func testInSetAndNullPredicates() async throws {
        let scope = try await makeScope()

        var inSet = request(scope)
        inSet.filter = .leaf(operation: .inSet, field: .address(scope.name),
                             value: .array([.string("a"), .string("c")]))
        let inSetNames = names(try await scope.runtime.project(inSet))
        XCTAssertEqual(inSetNames, ["a", "c"])

        var isNull = request(scope)
        isNull.filter = .leaf(operation: .isNull, field: .address(scope.score), value: nil)
        let nullNames = names(try await scope.runtime.project(isNull))
        XCTAssertEqual(nullNames, ["e"])
    }

    /// Silent coercion produces empty result sets that look like legitimate
    /// answers, so a mismatched operand must fail loudly instead.
    func testTypeMismatchFailsRatherThanCoercing() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.filter = .leaf(operation: .greaterThan, field: .address(scope.score),
                               value: .string("twenty"))

        do {
            _ = try await scope.runtime.project(request)
            XCTFail("expected typeMismatch")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.first?.code, "typeMismatch")
        }
    }

    // MARK: - Derived fields (§10.4)

    func testDerivedFieldsAreFilterableAndSortable() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest("""
        {"rows": [{"high": 20, "low": 5}, {"high": 30, "low": 25}, {"high": 12, "low": 2}]}
        """, into: runtime)
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let high = await runtime.address(for: "rows[].high", in: ingested.namespace)!
        let low = await runtime.address(for: "rows[].low", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.derive = [DerivedField(id: "spread", operation: .subtract,
                                       operands: [.address(high), .address(low)])]
        // Derivations happen before filtering and sorting, so a derived value
        // can be used by both.
        request.filter = .leaf(operation: .greaterThan, field: .derived("spread"), value: .integer(5))
        request.sort = [SortKey(field: .derived("spread"), direction: .descending)]
        request.fields = [("spread", FieldSelection(source: .derived("spread")))]

        let result = try await runtime.project(request)
        XCTAssertEqual(result.rows.compactMap { $0.asObject?["spread"] }, [.integer(15), .integer(10)])
    }

    func testCoalesceAndRoundToDerivations() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest("""
        {"rows": [{"primary": null, "backup": 7, "ratio": 3.14159}]}
        """, into: runtime)
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let primary = await runtime.address(for: "rows[].primary", in: ingested.namespace)!
        let backup = await runtime.address(for: "rows[].backup", in: ingested.namespace)!
        let ratio = await runtime.address(for: "rows[].ratio", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.derive = [
            DerivedField(id: "value", operation: .coalesce, operands: [.address(primary), .address(backup)]),
            DerivedField(id: "rounded", operation: .roundTo, operands: [.address(ratio)], literal: .integer(2)),
        ]
        request.fields = [
            ("value", FieldSelection(source: .derived("value"))),
            ("rounded", FieldSelection(source: .derived("rounded"))),
        ]

        let row = try await runtime.project(request).rows.first?.asObject
        XCTAssertEqual(row?["value"], .integer(7))
        XCTAssertEqual(row?["rounded"], .double(3.14))
    }

    func testUndefinedDerivedReferenceIsRejected() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.sort = [SortKey(field: .derived("nope"))]

        do {
            _ = try await scope.runtime.project(request)
            XCTFail("expected unknownDerivedField")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.first?.code, "unknownDerivedField")
        }
    }

    // MARK: - Formatting, units, accessibility (§12)

    /// The runtime does the time zone conversion and the formatting. A
    /// projection whose input is an ISO 8601 timestamp and whose output is
    /// "9 PM" is doing real work, and that work is requested explicitly.
    func testTimestampFormattingUsesRequestedZoneAndFormat() async throws {
        let scope = try await makeScope()
        var request = self.request(scope, context: RMATPFixtures.context(timeZone: "America/New_York"))
        request.fields = [("time", FieldSelection(source: .address(scope.when), format: .timeShort))]

        let eastern = try await scope.runtime.project(request)
        let easternTimes = eastern.rows.compactMap { $0.asObject?["time"]?.asString }
        XCTAssertEqual(normalizedSpaces(easternTimes.first), "8 PM")

        var utcRequest = self.request(scope, context: RMATPFixtures.context(timeZone: "UTC"))
        utcRequest.fields = [("time", FieldSelection(source: .address(scope.when), format: .timeShort))]
        let utc = try await scope.runtime.project(utcRequest)
        XCTAssertNotEqual(utc.rows.first?.asObject?["time"], eastern.rows.first?.asObject?["time"])
    }

    func testUnitConversionUsesDeclaredCanonicalUnit() async throws {
        let runtime = RMATPRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(periods: 3), into: runtime, url: RMATPFixtures.weatherURL())
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.selector = .first(1)
        request.fields = [
            ("f", FieldSelection(source: .address(temperature))),
            ("c", FieldSelection(source: .address(temperature), unit: .celsius, format: .numberInteger)),
        ]

        let row = try await runtime.project(request).rows.first?.asObject
        // The overlay declares Fahrenheit as canonical; 84°F is 28.9°C.
        XCTAssertEqual(row?["f"], .integer(84))
        XCTAssertEqual(row?["c"], .string("29"))
    }

    func testUnknownUnitIsRejectedWithTheSupportedList() async throws {
        let runtime = RMATPRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(periods: 2), into: runtime, url: RMATPFixtures.weatherURL())
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [("t", FieldSelection(source: .address(temperature), unit: .knots))]

        do {
            _ = try await runtime.project(request)
            XCTFail("expected unsupportedUnit")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "unsupportedUnit")
            let payload = RMATPJSON.encode(error.jsonValue)
            XCTAssertTrue(payload.contains("celsius"), "must carry the supported list: \(payload)")
        }
    }

    /// §12.4: the model chooses the intent, the runtime authors both strings.
    /// A field with `rendering.spoken` serializes as an object; a field with
    /// only a format stays a bare scalar.
    func testVisualAndSpokenRenderingPairs() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"bearing": 315, "speed": 1}]}"#, into: runtime)
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let bearing = await runtime.address(for: "rows[].bearing", in: ingested.namespace)!
        let speed = await runtime.address(for: "rows[].speed", in: ingested.namespace)!

        // Inference cannot know these are a bearing and a speed, so an overlay
        // declares it — which is the documented division of labour.
        await runtime.register(overlay: RMATPOverlay(
            id: OverlayID("ov_test"), version: 1,
            match: .init(host: "example.com", pathPattern: "/data.json"),
            fields: [
                "rows[].bearing": .init(semanticType: .bearing),
                "rows[].speed": .init(semanticType: .speed, canonicalUnit: .milesPerHour),
            ]
        ))
        let reingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"bearing": 315, "speed": 1}]}"#, into: runtime,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        var request = ProjectionRequest(resource: reingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [
            ("wind", FieldSelection(source: .address(bearing), rendering: .init(
                visual: .directionAbbreviated, spoken: .directionFull))),
            ("speed", FieldSelection(source: .address(speed), unit: .milesPerHour, rendering: .init(
                visual: .speedCompact, spoken: .speedSpoken))),
            ("plain", FieldSelection(source: .address(bearing), format: .numberInteger)),
        ]

        let row = try await runtime.project(request).rows.first?.asObject
        XCTAssertEqual(row?["wind"]?.asObject?["value"], .string("NW"))
        XCTAssertEqual(row?["wind"]?.asObject?["accessibilityValue"], .string("northwest"))
        // Singular, and the unit is never doubled — "1 mph mph" is what happens
        // when the model authors this string.
        XCTAssertEqual(row?["speed"]?.asObject?["value"], .string("1 mph"))
        XCTAssertEqual(row?["speed"]?.asObject?["accessibilityValue"], .string("1 mile per hour"))
        // Only a format: a bare scalar, not an object.
        XCTAssertEqual(row?["plain"], .string("315"))
    }

    func testUnsupportedFormatCarriesTheSupportedList() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.fields = [("t", FieldSelection(source: .address(scope.when), format: .temperatureCompact))]

        do {
            _ = try await scope.runtime.project(request)
            XCTFail("expected unsupportedFormat")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "unsupportedFormat")
            let payload = RMATPJSON.encode(error.jsonValue)
            XCTAssertTrue(payload.contains("time.short"))
        }
    }

    // MARK: - Validation (§13.4)

    /// All validation errors are reported at once: a small model repairs a list
    /// as cheaply as a single item.
    func testValidationReportsEveryErrorAtOnce() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.fields = [
            ("a", FieldSelection(source: .address(9_998))),
            ("b", FieldSelection(source: .address(9_999))),
        ]

        do {
            _ = try await scope.runtime.project(request)
            XCTFail("expected validation failure")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.count, 2)
            XCTAssertTrue(failure.errors.allSatisfy { $0.code == "unknownAddress" })
        }
    }

    func testAddressOutsideCollectionNamesTheValidFields() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest("""
        {"periods": [{"temp": 1}], "alerts": [{"severity": "high"}]}
        """, into: runtime)
        let periods = await runtime.address(for: "periods[]", in: ingested.namespace)!
        let severity = await runtime.address(for: "alerts[].severity", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = periods
        request.fields = [("s", FieldSelection(source: .address(severity)))]

        do {
            _ = try await runtime.project(request)
            XCTFail("expected addressOutsideCollection")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "addressOutsideCollection")
            let payload = RMATPJSON.encode(error.jsonValue)
            XCTAssertTrue(payload.contains("validFieldsInRequestedCollection"))
            XCTAssertTrue(payload.contains("actualCollection"))
        }
    }

    func testAliasCollisionIsRejected() async throws {
        let scope = try await makeScope()
        var request = self.request(scope)
        request.fields = [
            ("same", FieldSelection(source: .address(scope.name))),
            ("same", FieldSelection(source: .address(scope.score))),
        ]

        do {
            _ = try await scope.runtime.project(request)
            XCTFail("expected aliasCollision")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.first?.code, "aliasCollision")
        }
    }

    /// §5.7: a request citing an older revision stays meaningful, because
    /// addresses never rebind. Rejecting stale revisions wholesale would force
    /// an unnecessary re-inspection round trip and is prohibited.
    func testStaleSchemaRevisionIsAcceptedButUnknownOneIsNot() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/rev.json")!
        let first = try await RMATPFixtures.ingest(#"{"rows": [{"a": 1}]}"#, into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 2}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))
        let collection = await runtime.primaryCollection(of: second.resource)!
        let addressOfA = await runtime.address(for: "rows[].a", in: second.namespace)!

        var stale = ProjectionRequest(resource: second.resource, presentationContext: RMATPFixtures.context())
        stale.collection = collection
        stale.namespace = second.namespace
        stale.schemaRevision = first.schemaRevision
        stale.fields = [("a", FieldSelection(source: .address(addressOfA)))]
        let staleResult = try await runtime.project(stale)
        XCTAssertEqual(staleResult.rows.count, 1)

        var unknown = stale
        unknown.schemaRevision = 999
        do {
            _ = try await runtime.project(unknown)
            XCTFail("expected schemaRevisionUnknown")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.first?.code, "schemaRevisionUnknown")
        }
    }

    /// §13.1: dormant fields resolve to null only when the request opts in,
    /// and the result says which addresses that happened to.
    func testOnUnavailableNullReportsTheAffectedAddresses() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/optional.json")!
        _ = try await RMATPFixtures.ingest(#"{"rows": [{"a": 1, "b": 2}]}"#, into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))
        let collection = await runtime.primaryCollection(of: second.resource)!
        let addressOfB = await runtime.address(for: "rows[].b", in: second.namespace)!

        var request = ProjectionRequest(resource: second.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [("b", FieldSelection(source: .address(addressOfB), onUnavailable: .null))]

        let result = try await runtime.project(request)
        XCTAssertEqual(result.rows.first?.asObject?["b"], .null)
        XCTAssertEqual(result.meta.unavailableAddresses, [addressOfB])
    }

    // MARK: - Root scope

    /// A document that is not a table is still projectable: the root scope is
    /// one row, so non-tabular JSON needs no special case.
    func testRootScopeProjectsTopLevelFieldsAsOneRow() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"title": "Report", "count": 42}"#, into: runtime)
        let title = await runtime.address(for: "title", in: ingested.namespace)!
        let count = await runtime.address(for: "count", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.fields = [
            ("title", FieldSelection(source: .address(title))),
            ("count", FieldSelection(source: .address(count))),
        ]

        let result = try await runtime.project(request)
        XCTAssertEqual(result.rows.count, 1)
        XCTAssertEqual(result.rows.first?.asObject?["title"], .string("Report"))
        XCTAssertEqual(result.rows.first?.asObject?["count"], .integer(42))
    }

    // MARK: - Appendix B

    /// The specification's worked example, end to end: the model chose four
    /// fields, a row count, and two rendering intents — and never saw the
    /// payload, wrote a path, converted a time zone, or authored a
    /// screen-reader string.
    func testWorkedExample() async throws {
        let runtime = RMATPRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(periods: 24, includePrecipitation: true),
            into: runtime, url: RMATPFixtures.weatherURL())
        let namespace = ingested.namespace

        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let startTime = await runtime.address(for: "properties.periods[].startTime", in: namespace)!
        let temperature = await runtime.address(for: "properties.periods[].temperature", in: namespace)!
        let windSpeed = await runtime.address(for: "properties.periods[].windSpeed", in: namespace)!
        let condition = await runtime.address(for: "properties.periods[].shortForecast", in: namespace)!

        var request = ProjectionRequest(resource: ingested.resource,
                                        presentationContext: RMATPFixtures.context(unitSystem: .us))
        request.collection = collection
        request.filter = .all([.leaf(operation: .atOrAfterEvaluationTime, field: .address(startTime), value: nil)])
        request.selector = .offsetCount(offset: 0, count: 12)
        request.fields = [
            ("time", FieldSelection(source: .address(startTime), format: .timeShort)),
            ("temperature", FieldSelection(source: .address(temperature), format: .numberInteger)),
            ("wind", FieldSelection(source: .address(windSpeed))),
            ("condition", FieldSelection(source: .address(condition))),
        ]
        request.aggregate = AggregateSection(scope: .filtered, values: [
            ("overnightLow", AggregateSpec(operation: .min, field: .address(temperature))),
        ])

        let result = try await runtime.project(request)
        XCTAssertEqual(result.meta.returnedRows, 12)
        XCTAssertGreaterThan(result.meta.collectionRows, result.meta.returnedRows)
        XCTAssertEqual(result.rows.first?.asObject?.keys, ["time", "temperature", "wind", "condition"],
                       "output column order is the model's choice")
        XCTAssertNotNil(result.aggregates.first { $0.alias == "overnightLow" })

        // The payload never reaches the model: the manifest carries names and
        // addresses, not rows.
        let listing = ingested.manifest.listing()
        XCTAssertFalse(listing.contains("Mostly Clear\", \"windSpeed"))
        XCTAssertTrue(listing.contains("startTime"))
    }
}

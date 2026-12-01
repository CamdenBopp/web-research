// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPManifestTests.swift
//  BrowserKitTests
//
//  §5.5 (map-shaped objects), §6 (the manifest, its bounds, inspection, and
//  field search), and §7 (semantic-type inference and its limits).
//

import XCTest
@testable import BrowserKit

final class RMATPManifestTests: XCTestCase {

    // MARK: - Discoverability (§6.1, §6.6)

    /// For a wide resource the complete name index must ship: a names-only
    /// index for 437 fields is a few kilobytes and is what lets the model
    /// identify relevant fields without guessing. Rich metadata is bounded.
    func testWideResourceKeepsCompleteNameIndexAndBoundsRichMetadata() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.wideTable(columns: 437), into: runtime)
        let manifest = ingested.manifest

        XCTAssertEqual(manifest.fieldCount, 439, "every column must be discoverable")
        XCTAssertEqual(manifest.fields.count, 439)
        XCTAssertLessThanOrEqual(manifest.richMetadataCount, RMATPBounds.maxRichMetadataEntries)

        let withMetadata = manifest.fields.filter(\.hasRichMetadata)
        XCTAssertEqual(withMetadata.count, RMATPBounds.maxRichMetadataEntries)

        // The listing names every field, and says where the rest of the
        // metadata lives rather than silently omitting it.
        let listing = manifest.listing()
        XCTAssertTrue(listing.contains("column_436"))
        XCTAssertTrue(listing.contains("inspect(address)"))
    }

    /// §6.8: search rather than pagination, and matching must be deterministic
    /// and documented — no model inference involved.
    func testFieldSearchIsDeterministicAndScoped() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(), into: runtime)

        let first = try await runtime.searchFields(
            query: "temperature", withinCollection: nil, limit: 20, resource: ingested.resource)
        let second = try await runtime.searchFields(
            query: "temperature", withinCollection: nil, limit: 20, resource: ingested.resource)

        XCTAssertFalse(first.isEmpty)
        XCTAssertEqual(first.map(\.address), second.map(\.address), "search must be deterministic")
        XCTAssertTrue(first.contains { $0.path.hasSuffix("temperature") })

        // Exact name outranks substring: `temperature` before `temperatureUnit`.
        XCTAssertEqual(first.first?.name, "temperature")

        let scoped = try await runtime.searchFields(
            query: "temperature", withinCollection: 999, limit: 20, resource: ingested.resource)
        XCTAssertTrue(scoped.isEmpty, "an unknown collection scope must match nothing")
    }

    func testTokenPrefixSearchFindsCamelCasedFields() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"apparentTemperature": 1, "unrelated": 2}]}"#, into: runtime)

        let matches = try await runtime.searchFields(
            query: "temperature", withinCollection: nil, limit: 5, resource: ingested.resource)
        XCTAssertEqual(matches.first?.name, "apparentTemperature")
    }

    /// §6.7: inspection returns metadata plus observations for named addresses
    /// only, and never the payload.
    func testInspectionReturnsMetadataAndObservationsForNamedAddressesOnly() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(periods: 16), into: runtime)
        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!

        let (entries, errors) = try await runtime.inspect(
            addresses: [temperature, 9_999], resource: ingested.resource)

        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.address, temperature)
        XCTAssertNotNil(entries.first?.observation)
        XCTAssertEqual(errors.first?.code, "unknownAddress")
    }

    // MARK: - Observations (§6.5)

    /// A single sample conceals the facts that decide the interface. Null
    /// counts, empty counts, and distinct counts must all be reported.
    func testObservationsReportDistributionsNotSingleSamples() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(periods: 20), into: runtime)

        let direction = await runtime.address(
            for: "properties.periods[].windDirection", in: ingested.namespace)!
        let (entries, _) = try await runtime.inspect(addresses: [direction], resource: ingested.resource)
        guard case .lowCardinalityText(let summary)? = entries.first?.observation else {
            return XCTFail("wind direction should summarise as a low-cardinality domain")
        }
        XCTAssertTrue(summary.domainComplete)
        XCTAssertEqual(summary.rowCount, 20)
        // Every fifth row is empty; the count is what tells the model the UI
        // needs an empty state.
        XCTAssertEqual(summary.emptyCount, 4)

        let temperature = await runtime.address(
            for: "properties.periods[].temperature", in: ingested.namespace)!
        let (numericEntries, _) = try await runtime.inspect(
            addresses: [temperature], resource: ingested.resource)
        guard case .numeric(let numeric)? = numericEntries.first?.observation else {
            return XCTFail("temperature should summarise numerically")
        }
        XCTAssertEqual(numeric.minimum, 65)
        XCTAssertEqual(numeric.maximum, 84)
        XCTAssertEqual(numeric.nullCount, 0)
    }

    func testTimestampObservationReportsRangeAndMonotonicity() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(periods: 8), into: runtime)
        let startTime = await runtime.address(
            for: "properties.periods[].startTime", in: ingested.namespace)!

        let (entries, _) = try await runtime.inspect(addresses: [startTime], resource: ingested.resource)
        guard case .temporal(let summary)? = entries.first?.observation else {
            return XCTFail("startTime should summarise as a timestamp range")
        }
        XCTAssertTrue(summary.monotonic)
        XCTAssertLessThan(summary.earliest, summary.latest)
    }

    func testAllNullFieldReportsNullCountRatherThanVanishing() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.allNull, into: runtime)
        let measure = await runtime.address(for: "rows[].measure", in: ingested.namespace)!

        let (entries, _) = try await runtime.inspect(addresses: [measure], resource: ingested.resource)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.types, ["null"])
        XCTAssertTrue(entry.nullable)
        XCTAssertEqual(entry.observation?.nullCount, 3)
    }

    // MARK: - Map-shaped objects (§5.5)

    /// Keys that are data must not each become a permanent symbol; the object
    /// collapses to a collection with a synthetic `$key`.
    func testMapShapedObjectCollapsesToCollectionWithSyntheticKey() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.mapShaped(stations: 14), into: runtime)

        let collectionAddress = await runtime.address(for: "observations[]", in: ingested.namespace)
        XCTAssertNotNil(collectionAddress, "map-shaped object must become a collection")

        let keyAddress = await runtime.address(for: "observations[].$key", in: ingested.namespace)
        XCTAssertNotNil(keyAddress, "collapse must allocate a synthetic $key")

        // The individual data keys must NOT have become symbols.
        let dataKeyAddress = await runtime.address(for: "observations.10000", in: ingested.namespace)
        XCTAssertNil(dataKeyAddress, "data keys must not be allocated as fields")

        XCTAssertEqual(ingested.manifest.collections.first { $0.address == collectionAddress }?.rows, 14)
        XCTAssertTrue(ingested.manifest.listing().contains("keys are data"),
                      "detection must be visible in the manifest")
    }

    func testMapShapedRowsProjectWithTheirKey() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.mapShaped(stations: 10), into: runtime)
        let collection = await runtime.address(for: "observations[]", in: ingested.namespace)!
        let key = await runtime.address(for: "observations[].$key", in: ingested.namespace)!
        let temperature = await runtime.address(for: "observations[].temperature", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [
            ("station", FieldSelection(source: .address(key))),
            ("temp", FieldSelection(source: .address(temperature))),
        ]
        let result = try await runtime.project(request)

        XCTAssertEqual(result.rows.count, 10)
        XCTAssertEqual(result.rows.first?.asObject?["station"], .string("10000"))
        XCTAssertEqual(result.rows.first?.asObject?["temp"], .integer(10))
    }

    /// A small fixed-key object is schema, not data, and must stay addressed
    /// field-by-field.
    func testSmallFixedKeyObjectIsNotTreatedAsAMap() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"config": {"alpha": 1, "beta": 2, "gamma": 3}}"#, into: runtime)

        let alpha = await runtime.address(for: "config.alpha", in: ingested.namespace)
        XCTAssertNotNil(alpha)
        let collapsed = await runtime.address(for: "config[]", in: ingested.namespace)
        XCTAssertNil(collapsed)
    }

    // MARK: - Semantic types (§7)

    /// Inference is best-effort. A field whose semantic type cannot be inferred
    /// must be reported as its primitive type rather than guessed — a wrong
    /// semantic type produces confident, wrong formatting.
    func testUninferrableNumericFieldReportsPrimitiveTypeRatherThanGuessing() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"xyzzy": 41}, {"xyzzy": 42}]}"#, into: runtime)
        let address = await runtime.address(for: "rows[].xyzzy", in: ingested.namespace)!

        let entry = ingested.manifest.fields.first { $0.address == address }
        XCTAssertNil(entry?.semanticType, "an unrecognised number must not be assigned a semantic type")
        XCTAssertEqual(entry?.types, ["number"])
    }

    func testTimestampsAndUrlsAreInferredFromValues() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest("""
        {"rows": [
          {"when": "2026-07-25T21:00:00-04:00", "link": "https://example.com/a"},
          {"when": "2026-07-25T22:00:00-04:00", "link": "https://example.com/b"}
        ]}
        """, into: runtime)

        let when = await runtime.address(for: "rows[].when", in: ingested.namespace)!
        let link = await runtime.address(for: "rows[].link", in: ingested.namespace)!
        XCTAssertEqual(ingested.manifest.fields.first { $0.address == when }?.semanticType, "timestamp")
        XCTAssertEqual(ingested.manifest.fields.first { $0.address == link }?.semanticType, "url")
    }

    /// §7: `atOrAfterEvaluationTime` is available on timestamps and must not be
    /// advertised on plain text.
    func testTemporalPredicatesAreNotAdvertisedOnText() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest("""
        {"rows": [{"when": "2026-07-25T21:00:00-04:00", "note": "hello there friend"}]}
        """, into: runtime)

        let when = await runtime.address(for: "rows[].when", in: ingested.namespace)!
        let note = await runtime.address(for: "rows[].note", in: ingested.namespace)!
        let (entries, _) = try await runtime.inspect(addresses: [when, note], resource: ingested.resource)

        let timestamp = entries.first { $0.address == when }
        let text = entries.first { $0.address == note }
        XCTAssertTrue(timestamp?.supportedPredicates.contains("atOrAfterEvaluationTime") == true)
        XCTAssertFalse(text?.supportedPredicates.contains("atOrAfterEvaluationTime") == true)
    }

    // MARK: - Irregular data (§5.3, §18.3)

    /// Collections merge element schemas across all observed elements, not just
    /// the first — a key appearing only in the third row must still surface.
    func testIrregularArrayMergesAcrossAllElements() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.irregular, into: runtime)

        let extra = await runtime.address(for: "items[].extra", in: ingested.namespace)
        XCTAssertNotNil(extra, "a key present only in a later element must still be addressed")

        // `detail` is an object in some rows and a scalar in another.
        let detail = await runtime.address(for: "items[].detail", in: ingested.namespace)!
        let entry = ingested.manifest.fields.first { $0.address == detail }
        XCTAssertTrue(entry?.shapeUnstable == true, "mixed object/scalar shape must be flagged")
    }

    // MARK: - Overlays (§14)

    /// An overlay corrects what inference cannot know — that `temperature` is
    /// Fahrenheit while `dewpoint.value` is Celsius — without touching any
    /// address.
    func testOverlayEnrichesWithoutMovingAddresses() async throws {
        let bare = RMATPFixtures.bareRuntime()
        let overlaid = RMATPRuntime()
        let url = RMATPFixtures.weatherURL()
        let json = RMATPFixtures.weather()

        let withoutOverlay = try await RMATPFixtures.ingest(json, into: bare, url: url)
        let withOverlay = try await RMATPFixtures.ingest(json, into: overlaid, url: url)

        let path = "properties.periods[].temperature"
        let bareAddress = await bare.address(for: path, in: withoutOverlay.namespace)
        let overlaidAddress = await overlaid.address(for: path, in: withOverlay.namespace)
        XCTAssertEqual(bareAddress, overlaidAddress, "an overlay must not reallocate addresses")

        let entry = withOverlay.manifest.fields.first { $0.address == overlaidAddress }
        XCTAssertEqual(entry?.canonicalUnit, "fahrenheit")
        XCTAssertEqual(entry?.description, "Forecast ambient air temperature")

        let dewpoint = await overlaid.address(for: "properties.periods[].dewpoint.value",
                                              in: withOverlay.namespace)!
        let dewEntry = withOverlay.manifest.fields.first { $0.address == dewpoint }
        XCTAssertEqual(dewEntry?.canonicalUnit, "celsius", "sibling fields may use different units")
    }

    func testHiddenOverlayFieldsLeaveTheListingButKeepTheirAddress() async throws {
        let runtime = RMATPRuntime()
        let ingested = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(), into: runtime, url: RMATPFixtures.weatherURL())

        let generator = await runtime.address(for: "properties.forecastGenerator", in: ingested.namespace)
        XCTAssertNotNil(generator, "hidden is advisory to the listing, not to the symbol table")
        XCTAssertFalse(ingested.manifest.listing().contains("forecastGenerator"))
    }

    /// §14.5: an overlay may declare a field that does not exist in the
    /// payload. This is the sanctioned way to move provider-specific
    /// preprocessing out of the model's request and into the runtime.
    func testOverlaySyntheticFieldProjectsAndIsMarkedAsOverlayOrigin() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/comfort.json")!
        await runtime.register(overlay: RMATPOverlay(
            id: OverlayID("ov_comfort"), version: 1,
            match: .init(host: "example.com", pathPattern: "/comfort.json"),
            primaryCollection: "rows[]",
            syntheticFields: [
                .init(
                    path: "rows[].comfortIndex",
                    collectionPath: "rows[]",
                    semanticType: .count,
                    description: "Temperature minus humidity penalty",
                    derivation: SyntheticDerivation(
                        operation: .subtract,
                        operands: [
                            try CanonicalPath(parsing: "rows[].temp"),
                            try CanonicalPath(parsing: "rows[].humidity"),
                        ],
                        literal: nil
                    )
                )
            ]
        ))

        let ingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"temp": 80, "humidity": 30}, {"temp": 70, "humidity": 55}]}"#,
            into: runtime, url: url)

        let synthetic = await runtime.address(for: "rows[].comfortIndex", in: ingested.namespace)
        let address = try XCTUnwrap(synthetic, "synthetic field must receive an address")

        let entry = ingested.manifest.fields.first { $0.address == address }
        XCTAssertEqual(entry?.origin, .overlay)
        XCTAssertEqual(entry?.description, "Temperature minus humidity penalty")

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = await runtime.primaryCollection(of: ingested.resource)
        request.fields = [("comfort", FieldSelection(source: .address(address)))]

        let result = try await runtime.project(request)
        XCTAssertEqual(result.rows.compactMap { $0.asObject?["comfort"] }, [.integer(50), .integer(15)])
    }

    /// §4.3: path-pattern normalization is what lets two grid points share a
    /// symbol table. Without it every grid point mints its own and no cache
    /// ever hits.
    func testGridPointsShareANamespace() async throws {
        let runtime = RMATPRuntime()
        let first = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(), into: runtime, url: RMATPFixtures.weatherURL(office: "ILN", grid: "85,71"))
        let second = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(), into: runtime,
            url: RMATPFixtures.weatherURL(office: "PBZ", grid: "40,60"),
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        XCTAssertEqual(first.namespace, second.namespace)
        XCTAssertEqual(first.schemaRevision, second.schemaRevision)
        XCTAssertTrue(second.manifestReused, "the second grid point must skip the inspection pass")
    }

    /// §4.2: content changing must not regenerate the manifest.
    func testChangedValuesReuseTheManifest() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/hourly.json")!

        let first = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(startHour: 21), into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(startHour: 22), into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(3_600))

        XCTAssertEqual(first.schemaRevision, second.schemaRevision)
        XCTAssertTrue(second.manifestReused)
        XCTAssertNotEqual(first.resource, second.resource, "resources are still distinct identities")
    }

    /// A genuinely new field is information, so the revision moves and the
    /// manifest is rebuilt — with the existing addresses intact.
    func testNewFieldBumpsRevisionAndRebuildsManifest() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/hourly.json")!

        let first = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(includePrecipitation: false), into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            RMATPFixtures.weather(includePrecipitation: true), into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(3_600))

        XCTAssertGreaterThan(second.schemaRevision, first.schemaRevision)
        XCTAssertFalse(second.manifestReused)
        XCTAssertFalse(second.merge.newAddresses.isEmpty)
    }

    // MARK: - Symbol budget (§5.6)

    /// Exhaustion must fail loudly. A silently unallocated field is invisible
    /// to the model in exactly the way §2.7 forbids.
    func testSymbolBudgetExhaustionThrowsRatherThanSilentlyStopping() throws {
        var table = SymbolTable(namespace: NamespaceID("ns_test"))
        table.symbolBudget = 3

        for index in 0..<3 {
            _ = try table.resolveOrAllocate(
                CanonicalPath([.key("field\(index)")]), parentCollection: nil, isCollection: false)
        }
        XCTAssertThrowsError(
            try table.resolveOrAllocate(CanonicalPath([.key("overflow")]),
                                        parentCollection: nil, isCollection: false)
        ) { error in
            XCTAssertEqual((error as? RMATPError)?.code, "symbolBudgetExceeded")
        }
    }
}

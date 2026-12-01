// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  RMATPInvariantTests.swift
//  BrowserKitTests
//
//  §18.4 (schema mutation suite) and §18.5 (determinism suite).
//
//  These are the two suites the specification makes mandatory, and §2.7 is the
//  claim they exist to falsify:
//
//      No address resolves to a canonical path other than the one it was
//      originally bound to. Every address that cannot resolve fails explicitly.
//
//  Silent rebinding is a protocol violation, so a failure here is not a bug in
//  a feature — it means the implementation is not RMATP-conformant.
//

import XCTest
@testable import BrowserKit

final class RMATPInvariantTests: XCTestCase {

    // MARK: - §18.4 Schema mutation suite

    /// Records every address→path binding, applies a mutation, and asserts no
    /// binding moved. Run for each mutation the specification enumerates.
    private func assertNoRebinding(
        base: String,
        mutated: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/mutation.json")!

        let first = try await RMATPFixtures.ingest(base, into: runtime, url: url)
        let namespace = first.namespace

        var bindings: [Address: String] = [:]
        for address in 1...200 {
            guard let path = await runtime.canonicalPath(for: Address(address), in: namespace) else { continue }
            bindings[Address(address)] = path
        }
        XCTAssertFalse(bindings.isEmpty, "fixture produced no addresses", file: file, line: line)

        _ = try await RMATPFixtures.ingest(
            mutated, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(3_600))

        for (address, originalPath) in bindings {
            let currentPath = await runtime.canonicalPath(for: address, in: namespace)
            XCTAssertEqual(
                currentPath, originalPath,
                "address \(address) rebound from \(originalPath) to \(currentPath ?? "nil")",
                file: file, line: line
            )
        }
    }

    func testInsertingFieldsDoesNotRebindAddresses() async throws {
        // Before, between, and after existing fields — the case hierarchical
        // addressing gets wrong, since inserting renumbers everything after.
        try await assertNoRebinding(
            base: #"{"rows": [{"a": 1, "b": 2, "c": 3}]}"#,
            mutated: #"{"rows": [{"zero": 0, "a": 1, "middle": 9, "b": 2, "c": 3, "d": 4}]}"#
        )
    }

    func testRemovingAndRestoringFieldDoesNotRebind() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/restore.json")!

        let first = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 2, "c": 3}]}"#, into: runtime, url: url)
        let namespace = first.namespace
        let addressOfB = await runtime.address(for: "rows[].b", in: namespace)
        XCTAssertNotNil(addressOfB)

        // Absent for one fetch: dormant, not retired. Optional fields are
        // routinely absent and retirement is forever.
        _ = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "c": 3}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))
        let dormant = await runtime.lifecycle(of: addressOfB!, in: namespace)
        let dormantPath = await runtime.canonicalPath(for: addressOfB!, in: namespace)
        XCTAssertEqual(dormant, .dormant)
        XCTAssertEqual(dormantPath, "rows[].b")

        // Restored: active again, same address.
        _ = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 7, "c": 3}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(120))
        let restoredLifecycle = await runtime.lifecycle(of: addressOfB!, in: namespace)
        let restoredAddress = await runtime.address(for: "rows[].b", in: namespace)
        XCTAssertEqual(restoredLifecycle, .active)
        XCTAssertEqual(restoredAddress, addressOfB)
    }

    func testRenamingFieldAllocatesNewAddressAndLeavesOldBound() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/rename.json")!

        let first = try await RMATPFixtures.ingest(
            #"{"rows": [{"temp": 1, "other": 2}]}"#, into: runtime, url: url)
        let namespace = first.namespace
        let oldAddress = await runtime.address(for: "rows[].temp", in: namespace)!

        _ = try await RMATPFixtures.ingest(
            #"{"rows": [{"temperature": 1, "other": 2}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        // The renamed field is a different canonical path, so it is a different
        // symbol. The old address still means what it meant — and now fails
        // closed, because the field is absent.
        let newAddress = await runtime.address(for: "rows[].temperature", in: namespace)!
        let oldPath = await runtime.canonicalPath(for: oldAddress, in: namespace)
        let oldLifecycle = await runtime.lifecycle(of: oldAddress, in: namespace)
        XCTAssertNotEqual(oldAddress, newAddress)
        XCTAssertEqual(oldPath, "rows[].temp")
        XCTAssertEqual(oldLifecycle, .dormant)
    }

    func testWideningTypeDoesNotRebind() async throws {
        try await assertNoRebinding(
            base: #"{"rows": [{"measure": 1}, {"measure": 2}]}"#,
            mutated: #"{"rows": [{"measure": 1}, {"measure": "n/a"}]}"#
        )
    }

    func testWidenedTypeIsRecordedAndNeverNarrows() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/widen.json")!

        _ = try await RMATPFixtures.ingest(#"{"rows": [{"m": 1}]}"#, into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"m": "text"}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        let address = await runtime.address(for: "rows[].m", in: second.namespace)!
        let entry = second.manifest.fields.first { $0.address == address }
        XCTAssertEqual(entry?.types, ["number", "string"], "type set must widen, not flip")

        // A third fetch that is numeric again must not narrow the set back.
        let third = try await RMATPFixtures.ingest(
            #"{"rows": [{"m": 5}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(120))
        let thirdEntry = third.manifest.fields.first { $0.address == address }
        XCTAssertEqual(thirdEntry?.types, ["number", "string"])
    }

    func testNullabilityChangeDoesNotRebind() async throws {
        try await assertNoRebinding(
            base: #"{"rows": [{"a": 1, "b": "x"}]}"#,
            mutated: #"{"rows": [{"a": null, "b": null}]}"#
        )
    }

    /// A single null observation must not make the field null-typed, or the
    /// schema flaps and the manifest describes the field wrongly.
    func testNullObservationDoesNotDestroyKnownType() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/nulls.json")!

        _ = try await RMATPFixtures.ingest(#"{"rows": [{"m": 3}]}"#, into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"m": null}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        let address = await runtime.address(for: "rows[].m", in: second.namespace)!
        let entry = second.manifest.fields.first { $0.address == address }
        XCTAssertEqual(entry?.types, ["null", "number"])
        XCTAssertTrue(entry?.nullable == true)
    }

    func testReorderingObjectKeysDoesNotRebind() async throws {
        try await assertNoRebinding(
            base: #"{"rows": [{"a": 1, "b": 2, "c": 3}]}"#,
            mutated: #"{"rows": [{"c": 3, "b": 2, "a": 1}]}"#
        )
    }

    func testReorderingKeysDoesNotBumpSchemaRevision() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/reorder.json")!

        let first = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 2}]}"#, into: runtime, url: url)
        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"b": 20, "a": 10}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        // §5.4: values changing and key order differing gain no information,
        // so the manifest is reused and no inspection pass is needed.
        XCTAssertEqual(first.schemaRevision, second.schemaRevision)
        XCTAssertTrue(second.manifestReused)
    }

    func testFixedKeyObjectToMapShapedAndBackDoesNotRebind() async throws {
        // Below the map-key threshold this is an ordinary nested object; above
        // it, detection collapses it to a collection. Neither direction may
        // move an address that already exists.
        let fixed = #"{"readings": {"alpha": {"v": 1}, "beta": {"v": 2}}}"#
        var entries: [String] = []
        for index in 0..<12 { entries.append("\"\(20_000 + index)\": {\"v\": \(index)}") }
        let mapped = "{\"readings\": {\(entries.joined(separator: ", "))}}"

        try await assertNoRebinding(base: fixed, mutated: mapped)
        try await assertNoRebinding(base: mapped, mutated: fixed)
    }

    /// The failure mode §2.7 demands: a stale address that cannot resolve
    /// errors explicitly rather than resolving to a neighbour.
    func testStaleAddressFailsClosedRatherThanResolvingToNeighbour() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let url = URL(string: "https://example.com/stale.json")!

        let first = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 2, "c": 3}]}"#, into: runtime, url: url)
        let addressOfB = await runtime.address(for: "rows[].b", in: first.namespace)!
        let collection = await runtime.primaryCollection(of: first.resource)!

        let second = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "c": 3}]}"#, into: runtime, url: url,
            fetchedAt: RMATPFixtures.evaluationTime.addingTimeInterval(60))

        var request = ProjectionRequest(resource: second.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [("value", FieldSelection(source: .address(addressOfB)))]

        do {
            _ = try await runtime.project(request)
            XCTFail("projecting a dormant address must fail rather than return a neighbouring field")
        } catch let failure as RMATPValidationFailure {
            XCTAssertEqual(failure.errors.first?.code, "fieldUnavailable")
        }
    }

    func testUnknownAddressReportsNearbyFieldsForOneTurnRepair() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(
            #"{"rows": [{"a": 1, "b": 2, "c": 3}]}"#, into: runtime)
        let collection = await runtime.primaryCollection(of: ingested.resource)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.fields = [("x", FieldSelection(source: .address(9_999)))]

        do {
            _ = try await runtime.project(request)
            XCTFail("expected unknownAddress")
        } catch let failure as RMATPValidationFailure {
            let error = try XCTUnwrap(failure.errors.first)
            XCTAssertEqual(error.code, "unknownAddress")
            let payload = RMATPJSON.encode(error.jsonValue)
            XCTAssertTrue(payload.contains("nearbyFields"), "error must carry correction context: \(payload)")
        }
    }

    // MARK: - §18.5 Determinism suite

    /// With `evaluationTime` pinned, identical requests must produce
    /// byte-identical results — across runs and across cache-warm and
    /// cache-cold states. Divergence means ambient state is leaking into
    /// extraction (§8.1).
    func testIdenticalRequestsAreByteIdentical() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(), into: runtime)
        let request = try await weatherRequest(runtime: runtime, ingested: ingested)

        let first = try await runtime.project(request)
        let second = try await runtime.project(request)   // cache-warm
        let third = try await runtime.project(request)

        let encodedFirst = RMATPJSON.encode(first.jsonValue)
        XCTAssertEqual(encodedFirst, RMATPJSON.encode(second.jsonValue))
        XCTAssertEqual(encodedFirst, RMATPJSON.encode(third.jsonValue))
    }

    /// The same payload ingested into a fresh runtime — the "process restart"
    /// case — must allocate the same addresses and produce the same bytes.
    func testResultsSurviveAFreshRuntime() async throws {
        let json = RMATPFixtures.weather()

        let runtimeA = RMATPFixtures.bareRuntime()
        let ingestedA = try await RMATPFixtures.ingest(json, into: runtimeA)
        let resultA = try await runtimeA.project(weatherRequest(runtime: runtimeA, ingested: ingestedA))

        let runtimeB = RMATPFixtures.bareRuntime()
        let ingestedB = try await RMATPFixtures.ingest(json, into: runtimeB)
        let resultB = try await runtimeB.project(weatherRequest(runtime: runtimeB, ingested: ingestedB))

        XCTAssertEqual(ingestedA.namespace, ingestedB.namespace, "namespace derivation must be stable")
        XCTAssertEqual(ingestedA.resource, ingestedB.resource, "resource identity must be stable")
        XCTAssertEqual(RMATPJSON.encode(resultA.jsonValue), RMATPJSON.encode(resultB.jsonValue))
    }

    /// Time-relative predicates are evaluated against `evaluationTime`, so
    /// moving it changes the answer — and pinning it makes the answer fixed.
    func testEvaluationTimeIsHonouredRatherThanWallClock() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(periods: 24), into: runtime)
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let startTime = await runtime.address(for: "properties.periods[].startTime", in: ingested.namespace)!

        func matchedRows(at evaluationTime: Date) async throws -> Int {
            var request = ProjectionRequest(
                resource: ingested.resource,
                presentationContext: PresentationContext(
                    timeZone: "America/New_York", evaluationTime: evaluationTime))
            request.collection = collection
            request.filter = .leaf(operation: .atOrAfterEvaluationTime, field: .address(startTime), value: nil)
            request.fields = [("t", FieldSelection(source: .address(startTime)))]
            return try await runtime.project(request).meta.matchedRows
        }

        let early = try await matchedRows(at: RMATPFixtures.evaluationTime)
        let later = try await matchedRows(at: RMATPFixtures.evaluationTime.addingTimeInterval(6 * 3_600))
        XCTAssertGreaterThan(early, later, "later evaluation time must match fewer future hours")

        // Pinned: repeat the same instant, get the same count.
        let repeated = try await matchedRows(at: RMATPFixtures.evaluationTime)
        XCTAssertEqual(repeated, early)
    }

    func testEffectivePresentationContextIsEchoedIncludingDefaults() async throws {
        let runtime = RMATPFixtures.bareRuntime()
        let ingested = try await RMATPFixtures.ingest(RMATPFixtures.weather(), into: runtime)
        let result = try await runtime.project(weatherRequest(runtime: runtime, ingested: ingested))

        let echoed = result.effectivePresentationContext
        XCTAssertEqual(echoed.evaluationTime, RMATPFixtures.evaluationTime)
        XCTAssertEqual(echoed.timeZone, "America/New_York")
        XCTAssertEqual(echoed.calendar, "gregorian")

        let encoded = RMATPJSON.encode(result.jsonValue)
        XCTAssertTrue(encoded.contains("effectivePresentationContext"))
        XCTAssertTrue(encoded.contains("evaluationTime"))
    }

    // MARK: Helpers

    private func weatherRequest(
        runtime: RMATPRuntime,
        ingested: RMATPRuntime.IngestResult
    ) async throws -> ProjectionRequest {
        let collection = await runtime.primaryCollection(of: ingested.resource)!
        let startTime = await runtime.address(for: "properties.periods[].startTime", in: ingested.namespace)!
        let temperature = await runtime.address(for: "properties.periods[].temperature", in: ingested.namespace)!

        var request = ProjectionRequest(resource: ingested.resource, presentationContext: RMATPFixtures.context())
        request.collection = collection
        request.filter = .leaf(operation: .atOrAfterEvaluationTime, field: .address(startTime), value: nil)
        request.sort = [SortKey(field: .address(temperature), direction: .descending)]
        request.selector = .offsetCount(offset: 0, count: 5)
        request.fields = [
            ("time", FieldSelection(source: .address(startTime), format: .timeShort)),
            ("temperature", FieldSelection(source: .address(temperature), format: .numberInteger)),
        ]
        request.aggregate = AggregateSection(scope: .filtered, values: [
            ("low", AggregateSpec(operation: .min, field: .address(temperature))),
            ("hours", AggregateSpec(operation: .count)),
        ])
        return request
    }
}

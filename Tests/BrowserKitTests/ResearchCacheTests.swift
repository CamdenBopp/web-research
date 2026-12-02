// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class ResearchCacheTests: XCTestCase {
    private let url = URL(string: "https://example.com/document")!
    private func directory() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("webresearch-tests-" + UUID().uuidString) }
    func testDiskCacheSurvivesSessionRecreationAndPreservesCitations() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let transport = ResearchTestTransport([.init("Persistent evidence", headers:["Content-Type":"text/plain","ETag":"v1"])])
        let options = ResearchOptions(diskCacheDirectory:dir)
        let first = try await PageSession(transport:transport, options:options).fetch(url)
        let second = try await PageSession(transport:transport, options:options).fetch(url)
        XCTAssertTrue(second.wasCached)
        XCTAssertEqual(first.document.id, second.document.id)
        XCTAssertEqual(first.document.citation(for:"Persistent evidence")?.id, second.document.citation(for:"Persistent evidence")?.id)
        let count = await transport.requests.count; XCTAssertEqual(count,1)
    }
    func testETag304ReusesSnapshotThenChangedRepresentationGetsNewID() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let transport = ResearchTestTransport([
            .init("Version one", headers:["Content-Type":"text/plain","ETag":"W/\"v1\""]),
            .init("", headers:[:], status:304),
            .init("Version two", headers:["Content-Type":"text/plain","ETag":"v2"])
        ])
        let options = ResearchOptions(cacheLifetime:0, diskCacheDirectory:dir)
        let one = try await PageSession(transport:transport, options:options).fetch(url)
        let two = try await PageSession(transport:transport, options:options).fetch(url)
        let three = try await PageSession(transport:transport, options:options).fetch(url)
        let requests = await transport.requests
        XCTAssertEqual(requests[1].value(forHTTPHeaderField:"If-None-Match"), "W/\"v1\"")
        XCTAssertTrue(two.wasCached)
        XCTAssertEqual(one.document.id,two.document.id)
        XCTAssertEqual(two.text,"Version one")
        XCTAssertEqual(two.document.fetchedAt,one.document.fetchedAt)
        XCTAssertGreaterThanOrEqual(two.document.http.validatedAt,one.document.http.validatedAt)
        XCTAssertNotEqual(three.document.id,one.document.id)
    }
    func testLastModifiedValidatorAndServerNoCacheOverrideLocalLifetime() async throws {
        let transport = ResearchTestTransport([
            .init("Evidence", headers:["Content-Type":"text/plain","Last-Modified":"Wed, 02 Dec 2026 10:00:00 GMT","Cache-Control":"no-cache"]),
            .init("",headers:[:],status:304)
        ])
        let session = PageSession(transport:transport)
        _ = try await session.fetch(url); _ = try await session.fetch(url)
        let requests = await transport.requests
        XCTAssertEqual(requests.count,2)
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField:"If-Modified-Since"),"Wed, 02 Dec 2026 10:00:00 GMT")
    }
    func testNoStorePreventsMemoryAndDiskStorage() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let transport = ResearchTestTransport([
            .init("One",headers:["Content-Type":"text/plain","Cache-Control":"private, no-store"]),
            .init("Two",headers:["Content-Type":"text/plain","Cache-Control":"no-store"])
        ])
        let session = PageSession(transport:transport, options:.init(diskCacheDirectory:dir))
        _ = try await session.fetch(url)
        let second = try await session.fetch(url)
        XCTAssertEqual(second.text,"Two"); XCTAssertFalse(second.wasCached)
        XCTAssertTrue((try? FileManager.default.contentsOfDirectory(atPath:dir.path))?.isEmpty ?? true)
    }
    func testCorruptCacheIsIgnoredAndReported() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let options = ResearchOptions(diskCacheDirectory:dir)
        _ = try await PageSession(transport:ResearchTestTransport([.init("One")]),options:options).fetch(url)
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil).first)
        try Data("corrupt".utf8).write(to:file)
        let session = PageSession(transport:ResearchTestTransport([.init("Two")]),options:options)
        let result = try await session.fetch(url)
        XCTAssertEqual(result.text,"Two")
        let diagnostics = await session.cacheDiagnostics(); XCTAssertFalse(diagnostics.isEmpty)
    }
    func testDiskBudgetEvictsEntriesAndLeavesUnrelatedFilesAlone() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let unrelated = dir.appendingPathComponent("keep.txt"); try Data("Keep".utf8).write(to:unrelated)
        let options = ResearchOptions(diskCacheDirectory:dir, maximumDiskCacheBytes:8000)
        let body = String(repeating:"x",count:1500)
        let session = PageSession(transport:ResearchTestTransport([.init(body),.init(body),.init(body)]),options:options)
        for index in 0..<3 { _ = try await session.fetch(URL(string:"https://example.com/\(index)")!) }
        let files = try FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:[.fileSizeKey]).filter { $0.pathExtension == "json" }
        XCTAssertFalse(files.isEmpty); XCTAssertLessThan(files.count,3)
        XCTAssertLessThanOrEqual(try files.reduce(0) { $0 + (try $1.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) },8000)
        XCTAssertTrue(FileManager.default.fileExists(atPath:unrelated.path))
    }
    func testOpaqueTranscriptProviderDoesNotSharePersistentDocuments() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let options = ResearchOptions(diskCacheDirectory:dir)
        let url = URL(string:"https://youtu.be/aircAruvnKk")!
        let first = try await PageSession(transcriptProvider:Captions(text:"English"),options:options).fetch(url)
        let second = try await PageSession(transcriptProvider:Captions(text:"Français"),options:options).fetch(url)
        XCTAssertNotEqual(first.document.body,second.document.body)
        XCTAssertFalse(second.wasCached)
    }
    func testClearCacheAndNamespaceIsolation() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let transport = ResearchTestTransport([.init("One"),.init("Two"),.init("Three")])
        let session = PageSession(transport:transport,options:.init(diskCacheDirectory:dir,cacheNamespace:"one"))
        _ = try await session.fetch(url)
        let other = try await PageSession(transport:transport,options:.init(diskCacheDirectory:dir,cacheNamespace:"two")).fetch(url)
        XCTAssertEqual(other.text,"Two")
        await session.clearCache()
        let refreshed = try await session.fetch(url); XCTAssertEqual(refreshed.text,"Three")
        let preserved = try await PageSession(transport:transport,options:.init(diskCacheDirectory:dir,cacheNamespace:"two")).fetch(url)
        XCTAssertTrue(preserved.wasCached); XCTAssertEqual(preserved.text,"Two")
    }
    func testSecondaryResponseFreshnessControlsCompositeDocument() async throws {
        let html = "<html><body><article><h1>Child</h1><p>" + String(repeating:"Child evidence is complete and readable. ",count:12) + "</p></article></body></html>"
        let stub = "<meta http-equiv='refresh' content='0; url=https://example.com/child'>"
        let transport = ResearchTestTransport([
            .init(stub,headers:["Content-Type":"text/html","ETag":"stub","Cache-Control":"max-age=3600"]),
            .init(html,headers:["Content-Type":"text/html","Cache-Control":"no-cache"]),
            .init(stub,headers:["Content-Type":"text/html","ETag":"stub","Cache-Control":"max-age=3600"]),
            .init(html,headers:["Content-Type":"text/html","Cache-Control":"no-cache"])
        ])
        let session = PageSession(transport:transport)
        _ = try await session.fetch(url); _ = try await session.fetch(url)
        let requests = await transport.requests
        XCTAssertEqual(requests.count,4)
        XCTAssertNil(requests[2].value(forHTTPHeaderField:"If-None-Match"),"The stub's ETag cannot validate its destination's body")
    }
    func testStableTranscriptIdentitiesPartitionDiskCacheByLanguage() async throws {
        let dir = directory(); defer { try? FileManager.default.removeItem(at:dir) }
        let options = ResearchOptions(diskCacheDirectory:dir)
        let video = URL(string:"https://youtu.be/aircAruvnKk")!
        _ = try await PageSession(transcriptProvider:IdentifiedCaptions(language:"en"),options:options).fetch(video)
        let french = try await PageSession(transcriptProvider:IdentifiedCaptions(language:"fr"),options:options).fetch(video)
        let english = try await PageSession(transcriptProvider:IdentifiedCaptions(language:"en"),options:options).fetch(video)
        XCTAssertFalse(french.wasCached); XCTAssertTrue(english.wasCached)
        XCTAssertTrue(french.document.body.contains("fr caption"))
        XCTAssertTrue(english.document.body.contains("en caption"))
    }
    private struct IdentifiedCaptions: YouTubeTranscriptProvider {
        let language:String
        var cacheIdentifier:String? { "fixture:"+language }
        func transcript(for videoID:String) async throws -> YouTubeTranscript? {
            .init(videoID:videoID,languageCode:language,segments:[.init(text:language+" caption",startTime:0)])
        }
    }
    func testMemoryByteBudgetCanDisableMemoryReuse() async throws {
        let transport = ResearchTestTransport([.init("One"),.init("Two")])
        let session = PageSession(transport:transport,options:.init(maximumMemoryCacheBytes:0))
        _ = try await session.fetch(url)
        let result = try await session.fetch(url)
        XCTAssertEqual(result.text,"Two"); XCTAssertFalse(result.wasCached)
    }
    private struct Captions: YouTubeTranscriptProvider {
        let text: String
        func transcript(for videoID:String) async throws -> YouTubeTranscript? { .init(videoID:videoID,segments:[.init(text:text,startTime:0)]) }
    }
}

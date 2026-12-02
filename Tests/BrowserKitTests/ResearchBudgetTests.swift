// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import XCTest
@testable import BrowserKit

final class ResearchBudgetTests: XCTestCase {
    func testOperationDeadlineReturnsWithoutWaitingForNonCooperativeProvider() async throws {
        let options = ResearchOptions(requestTimeout:0.1, operationTimeout:0.03)
        let start = ContinuousClock.now
        do {
            _ = try await PageSession(transcriptProvider:NonCooperativeCaptions(),options:options).fetch(URL(string:"https://youtu.be/aircAruvnKk")!)
            XCTFail("Expected deadline")
        } catch { XCTAssertEqual(error as? ResearchError,.deadlineExceeded) }
        XCTAssertLessThan(start.duration(to:.now),.milliseconds(500))
    }
    func testCancelledFetchCancelsUnderlyingTransportAndReleasesPermit() async throws {
        let transport = CancellationTransport()
        let session = PageSession(transport:transport,options:.init(maximumConcurrentRequests:1,maximumRequestsPerHost:1))
        let task = Task { try await session.fetch(URL(string:"https://example.com/slow")!) }
        await transport.started()
        task.cancel()
        do { _ = try await task.value; XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
        let result = try await session.fetch(URL(string:"https://example.com/fast")!)
        XCTAssertEqual(result.text,"Fast")
        let cancelled = await transport.cancelled
        XCTAssertEqual(cancelled,1)
    }
    func testCancellingQueuedRequestDoesNotStrandQueue() async throws {
        let transport = CancellationTransport()
        let session = PageSession(transport:transport,options:.init(maximumConcurrentRequests:1,maximumRequestsPerHost:1))
        let first = Task { try await session.fetch(URL(string:"https://example.com/slow")!) }
        await transport.started()
        let queued = Task { try await session.fetch(URL(string:"https://example.com/queued")!) }
        await Task.yield(); queued.cancel()
        do { _ = try await queued.value; XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
        first.cancel(); _ = try? await first.value
        let result = try await session.fetch(URL(string:"https://example.com/fast")!)
        XCTAssertEqual(result.text,"Fast")
    }
    func testConcurrentIdenticalFetchesCoalesce() async throws {
        let transport = CoalescingTransport()
        let session = PageSession(transport:transport)
        let url = URL(string:"https://example.com/shared")!
        async let first = session.fetch(url)
        async let second = session.fetch(url)
        let results = try await [first,second]
        XCTAssertEqual(results[0].document.id,results[1].document.id)
        let calls = await transport.calls; XCTAssertEqual(calls,1)
    }
    func testInvalidOptionsFailBeforeNetwork() async throws {
        let transport = ResearchTestTransport([])
        let session = PageSession(transport:transport,options:.init(maximumConcurrentRequests:0))
        do { _ = try await session.fetch(URL(string:"https://example.com/")!); XCTFail() }
        catch { XCTAssertEqual(error as? ResearchError,.invalidOptions) }
        let count = await transport.requests.count; XCTAssertEqual(count,0)
    }
    func testCustomTransportDownloadLimitAndTypedTruncation() async throws {
        let url = URL(string:"https://example.com/text")!
        do {
            _ = try await PageSession(transport:ResearchTestTransport([.init(String(repeating:"x",count:2000))]), options:.init(maximumDownloadBytes:1000)).fetch(url)
            XCTFail()
        } catch { XCTAssertEqual(error as? ResearchError,.downloadLimitExceeded(1000)) }
        let result = try await PageSession(transport:ResearchTestTransport([.init(String(repeating:"x",count:2000))]), options:.init(maximumDocumentCharacters:512)).fetch(url)
        XCTAssertLessThanOrEqual(result.document.body.count,512)
        XCTAssertTrue(result.document.warnings.contains { $0.contains("truncated") })
        XCTAssertEqual(result.text.count,512)
        XCTAssertNil(result.document.citation(for:"Content truncated at"))
    }
    func testURLSessionStreamingRejectsDeclaredAndUndeclaredOversizedBodies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BudgetURLProtocol.self]
        let session = URLSession(configuration:configuration)
        defer { session.invalidateAndCancel() }
        for path in ["declared","streamed"] {
            do {
                _ = try await PageSession(transport:URLSessionTransport(session:session),options:.init(maximumDownloadBytes:1024)).fetch(URL(string:"https://budget.invalid/\(path)")!)
                XCTFail()
            } catch { XCTAssertEqual(error as? ResearchError,.downloadLimitExceeded(1024)) }
        }
    }
    private struct NonCooperativeCaptions: YouTubeTranscriptProvider {
        func transcript(for videoID:String) async throws -> YouTubeTranscript? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline:.now()+1) { continuation.resume(returning:nil) }
            }
        }
    }
    private actor CancellationTransport: HTTPTransport {
        var waiter: CheckedContinuation<Void,Never>?
        var hasStarted = false
        var cancelled = 0
        func started() async {
            if hasStarted { return }
            await withCheckedContinuation { waiter = $0 }
        }
        func data(for request:URLRequest) async throws -> (Data,URLResponse) {
            if request.url!.path == "/slow" {
                hasStarted = true; waiter?.resume(); waiter = nil
                do { try await Task.sleep(for:.seconds(10)) }
                catch { cancelled += 1; throw error }
            }
            return (Data("Fast".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"text/plain"])!)
        }
    }
    private actor CoalescingTransport: HTTPTransport {
        var calls = 0
        func data(for request:URLRequest) async throws -> (Data,URLResponse) {
            calls += 1; try await Task.sleep(for:.milliseconds(50))
            return (Data("Shared evidence".utf8),HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:["Content-Type":"text/plain"])!)
        }
    }
    private final class BudgetURLProtocol: URLProtocol, @unchecked Sendable {
        override class func canInit(with request:URLRequest) -> Bool { request.url?.host == "budget.invalid" }
        override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
        override func startLoading() {
            var headers = ["Content-Type":"text/plain"]
            if request.url!.path == "/declared" { headers["Content-Length"] = "100000" }
            client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:"HTTP/1.1",headerFields:headers)!,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:Data(repeating:120,count:2048))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}

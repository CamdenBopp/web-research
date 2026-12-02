// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

public struct ResearchOptions: Sendable, Hashable, Codable {
    public var requestTimeout: TimeInterval
    public var operationTimeout: TimeInterval
    public var maximumDownloadBytes: Int
    public var maximumHTMLBytes: Int
    public var maximumDocumentCharacters: Int
    public var maximumConcurrentRequests: Int
    public var maximumRequestsPerHost: Int
    public var cacheLifetime: TimeInterval
    public var maximumMemoryCacheEntries: Int
    public var maximumMemoryCacheBytes: Int
    public var diskCacheDirectory: URL?
    public var maximumDiskCacheBytes: Int
    public var cacheNamespace: String
    public var executesJavaScript: Bool

    public init(requestTimeout: TimeInterval = 12, operationTimeout: TimeInterval = 30,
                maximumDownloadBytes: Int = 8_000_000, maximumHTMLBytes: Int = 1_500_000,
                maximumDocumentCharacters: Int = 1_000_000, maximumConcurrentRequests: Int = 4,
                maximumRequestsPerHost: Int = 2, cacheLifetime: TimeInterval = 900,
                maximumMemoryCacheEntries: Int = 24, maximumMemoryCacheBytes: Int = 64_000_000, diskCacheDirectory: URL? = nil,
                maximumDiskCacheBytes: Int = 64_000_000, cacheNamespace: String = "default",
                executesJavaScript: Bool = true) {
        self.requestTimeout = requestTimeout; self.operationTimeout = operationTimeout
        self.maximumDownloadBytes = maximumDownloadBytes; self.maximumHTMLBytes = maximumHTMLBytes
        self.maximumDocumentCharacters = maximumDocumentCharacters
        self.maximumConcurrentRequests = maximumConcurrentRequests; self.maximumRequestsPerHost = maximumRequestsPerHost
        self.cacheLifetime = cacheLifetime; self.maximumMemoryCacheEntries = maximumMemoryCacheEntries
        self.maximumMemoryCacheBytes = maximumMemoryCacheBytes
        self.diskCacheDirectory = diskCacheDirectory; self.maximumDiskCacheBytes = maximumDiskCacheBytes
        self.cacheNamespace = cacheNamespace; self.executesJavaScript = executesJavaScript
    }
    func validate() throws {
        guard requestTimeout.isFinite, requestTimeout > 0, requestTimeout <= 86_400,
              operationTimeout.isFinite, operationTimeout > 0, operationTimeout <= 86_400,
              cacheLifetime.isFinite, cacheLifetime >= 0,
              maximumDownloadBytes > 0, maximumDownloadBytes <= Int.max / 4,
              maximumHTMLBytes > 0, maximumDocumentCharacters >= 256,
              maximumDocumentCharacters <= Int.max / 4, maximumConcurrentRequests > 0,
              maximumRequestsPerHost > 0, maximumMemoryCacheEntries >= 0, maximumMemoryCacheBytes >= 0,
              maximumDiskCacheBytes > 0, diskCacheDirectory == nil || diskCacheDirectory?.isFileURL == true else { throw ResearchError.invalidOptions }
    }
    var extractionIdentity: String {
        "v2|\(researchHash(cacheNamespace))|\(maximumHTMLBytes)|\(maximumDocumentCharacters)|\(executesJavaScript)"
    }
}

public enum ResearchError: Error, Sendable, Equatable, LocalizedError {
    case invalidOptions, deadlineExceeded, downloadLimitExceeded(Int)
    case unsupportedContentType(String), httpStatus(Int), newsIndexLink, emptyContent, accessChallenge
    case invalidNotModifiedResponse, emptyQuery, noSearchEngines
    public var errorDescription: String? {
        switch self {
        case .invalidOptions: return "Research options contain invalid limits or time intervals."
        case .deadlineExceeded: return "The research operation exceeded its deadline."
        case .downloadLimitExceeded(let bytes): return "The response exceeded the \(bytes)-byte download limit."
        case .unsupportedContentType(let type): return "Unsupported content type \"\(type)\" — only HTML, plain text, structured data, and PDF pages can be read."
        case .httpStatus(let code): return "Server returned HTTP \(code)."
        case .newsIndexLink: return "This is a Google News index link that only serves a JavaScript redirect. Search the article's headline with web_search and fetch the publisher's URL instead."
        case .emptyContent: return "No readable content found on the page."
        case .accessChallenge: return "The site returned a browser verification challenge instead of page content. Try another source or open the URL in a browser."
        case .invalidNotModifiedResponse: return "The server returned 304 without a cached representation."
        case .emptyQuery: return "Enter a query."
        case .noSearchEngines: return "Select at least one search engine."
        }
    }
}

/// A deadline returns promptly even when a third-party provider ignores cancellation.
/// The losing work is cancelled, and its eventual result is discarded.
func researchDeadline<T: Sendable>(_ seconds: TimeInterval, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let race = ResearchRace<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            let work = Task {
                do { await race.finish(.success(try await operation())) }
                catch { await race.finish(.failure(error)) }
            }
            let timer = Task {
                do {
                    try await Task.sleep(for: .seconds(seconds))
                    await race.finish(.failure(ResearchError.deadlineExceeded))
                } catch {}
            }
            Task { await race.register(continuation, tasks: [work, timer]) }
        }
    } onCancel: { Task { await race.finish(.failure(CancellationError())) } }
}

private actor ResearchRace<T: Sendable> {
    var result: Result<T, Error>?
    var continuation: CheckedContinuation<T, Error>?
    var tasks: [Task<Void, Never>] = []
    func register(_ continuation: CheckedContinuation<T, Error>, tasks: [Task<Void, Never>]) {
        if let result {
            tasks.forEach { $0.cancel() }; continuation.resume(with: result)
        } else { self.continuation = continuation; self.tasks = tasks }
    }
    func finish(_ result: Result<T, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let continuation = self.continuation; self.continuation = nil
        let tasks = self.tasks; self.tasks = []
        tasks.forEach { $0.cancel() }; continuation?.resume(with: result)
    }
}

actor ResearchLimiter {
    private struct Waiter {
        let id: UUID; let host: String; let continuation: CheckedContinuation<UUID, Error>
    }
    private let total: Int, perHost: Int
    private var active: [UUID: String] = [:]
    private var waiting: [Waiter] = []
    init(total: Int, perHost: Int) { self.total = total; self.perHost = perHost }
    func run<T: Sendable>(host: String, operation: @Sendable () async throws -> T) async throws -> T {
        let token = try await acquire(host: host)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            release(token); return result
        } catch { release(token); throw error }
    }
    private func acquire(host: String) async throws -> UUID {
        try Task.checkCancellation()
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting.append(Waiter(id: id, host: host, continuation: continuation)); drain()
            }
        } onCancel: { Task { await self.cancel(id) } }
    }
    private func release(_ id: UUID) { active[id] = nil; drain() }
    private func cancel(_ id: UUID) {
        if let index = waiting.firstIndex(where: { $0.id == id }) {
            waiting.remove(at: index).continuation.resume(throwing: CancellationError())
        } else { active[id] = nil }
        drain()
    }
    private func drain() {
        while active.count < total,
              let index = waiting.firstIndex(where: { waiter in active.values.filter { $0 == waiter.host }.count < perHost }) {
            let waiter = waiting.remove(at: index)
            active[waiter.id] = waiter.host; waiter.continuation.resume(returning: waiter.id)
        }
    }
}

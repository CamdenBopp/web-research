// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Injectable model-independent search seam for apps and deterministic tests.
public protocol ResearchSearchProvider: Sendable {
    func search(_ query: String, engine: BrowserSearch.Engine) async throws -> BrowserSearch.Result
}

public struct ResearchFetchFailure: Codable, Sendable {
    public enum Code: String, Codable, Sendable { case deadline, downloadLimit, http, unsupportedContent, emptyContent, accessChallenge, configuration, transport }
    public let code: Code
    public let message: String
    public let statusCode: Int?
    init(_ error: Error) {
        message = error.localizedDescription
        if let failure = error as? ResearchError {
            switch failure {
            case .deadlineExceeded: code = .deadline; statusCode = nil
            case .downloadLimitExceeded: code = .downloadLimit; statusCode = nil
            case .httpStatus(let status): code = .http; statusCode = status
            case .unsupportedContentType: code = .unsupportedContent; statusCode = nil
            case .emptyContent: code = .emptyContent; statusCode = nil
            case .accessChallenge: code = .accessChallenge; statusCode = nil
            case .invalidOptions: code = .configuration; statusCode = nil
            default: code = .transport; statusCode = nil
            }
        } else { code = .transport; statusCode = nil }
    }
}
public struct ResearchFetchResult: Sendable, Codable {
    public let url: URL
    public let document: ResearchDocument?
    public let failure: ResearchFetchFailure?
    public let wasCached: Bool
}
public struct ResearchReport: Sendable, Codable {
    public let query: String
    public let search: BrowserSearch.Result
    /// Input order is preserved. Individual source failures are retained.
    public let sources: [ResearchFetchResult]
}

public final class ResearchSession: Sendable {
    public let options: ResearchOptions
    private let pages: PageSession
    private let searchProvider: any ResearchSearchProvider
    private let searchLimiter: ResearchLimiter

    public init(options: ResearchOptions = .init(), transport: any HTTPTransport = URLSessionTransport.shared,
                transcriptProvider: (any YouTubeTranscriptProvider)? = nil,
                searchSession: URLSession = .shared, searchProvider: (any ResearchSearchProvider)? = nil) {
        self.options = options
        let limiter = ResearchLimiter(total: max(1, options.maximumConcurrentRequests), perHost: max(1, options.maximumRequestsPerHost))
        self.pages = PageSession(transport: transport, transcriptProvider: transcriptProvider, options: options, sharedLimiter: limiter)
        self.searchProvider = searchProvider ?? NativeResearchSearch(session: searchSession, options: options)
        self.searchLimiter = limiter
    }
    public func search(_ query: String, engines: [BrowserSearch.Engine] = [.web, .wikipedia], limit: Int = 20) async throws -> BrowserSearch.Result {
        try options.validate()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ResearchError.emptyQuery }
        guard limit > 0 else { throw ResearchError.invalidOptions }
        var seen = Set<BrowserSearch.Engine>()
        let engines = engines.filter { seen.insert($0).inserted }
        guard !engines.isEmpty else { throw ResearchError.noSearchEngines }
        return try await researchDeadline(options.operationTimeout) { [self] in
            let responses = try await withThrowingTaskGroup(of: (Int, BrowserSearch.Result).self) { group in
                for (index, engine) in engines.enumerated() {
                    group.addTask {
                        do {
                            let result = try await researchDeadline(self.options.requestTimeout) {
                                try await self.searchLimiter.run(host: engine.requestHost) { try await self.searchProvider.search(query, engine: engine) }
                            }
                            return (index, result)
                        } catch is CancellationError { throw CancellationError() }
                        catch { return (index, BrowserSearch.Result(hits: [], diagnostics: ["\(engine.rawValue): \(error.localizedDescription)"])) }
                    }
                }
                var results: [(Int, BrowserSearch.Result)] = []
                for try await result in group { results.append(result) }
                try Task.checkCancellation()
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
            return Self.merge(responses, limit: limit)
        }
    }
    public func fetch(_ url: URL) async throws -> ResearchDocument { try await pages.fetch(url).document }
    public func fetchAll(_ urls: [URL]) async throws -> [ResearchFetchResult] {
        try options.validate(); try Task.checkCancellation()
        return try await researchDeadline(options.operationTimeout) { [self] in
            try await withThrowingTaskGroup(of: (Int, ResearchFetchResult).self) { group in
                var next = 0
                func add(_ index: Int) {
                    group.addTask {
                        do {
                            let page = try await self.pages.fetch(urls[index])
                            return (index, ResearchFetchResult(url: urls[index], document: page.document, failure: nil, wasCached: page.wasCached))
                        } catch is CancellationError { throw CancellationError() }
                        catch { return (index, ResearchFetchResult(url: urls[index], document: nil, failure: .init(error), wasCached: false)) }
                    }
                }
                while next < min(urls.count, self.options.maximumConcurrentRequests) { add(next); next += 1 }
                var results: [(Int, ResearchFetchResult)] = []
                while let result = try await group.next() {
                    results.append(result)
                    if next < urls.count { add(next); next += 1 }
                }
                try Task.checkCancellation()
                return results.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
    }
    public func research(_ query: String, engines: [BrowserSearch.Engine] = [.web, .wikipedia], maximumSources: Int = 5) async throws -> ResearchReport {
        try options.validate()
        guard maximumSources >= 0 else { throw ResearchError.invalidOptions }
        return try await researchDeadline(options.operationTimeout) { [self] in
            let results = try await search(query, engines: engines)
            let sources = try await fetchAll(Array(results.hits.prefix(maximumSources).map(\.url)))
            return ResearchReport(query: query, search: results, sources: sources)
        }
    }
    public func clearCache() async { await pages.clearCache() }
    public func cacheDiagnostics() async -> [String] { await pages.cacheDiagnostics() }

    private static func merge(_ responses: [BrowserSearch.Result], limit: Int) -> BrowserSearch.Result {
        var hits: [String: BrowserSearch.Hit] = [:], scores: [String: Double] = [:], order: [String] = []
        var diagnostics: [String] = []
        for response in responses {
            diagnostics += response.diagnostics
            for (rank, hit) in response.hits.enumerated() {
                guard ["http", "https"].contains(hit.url.scheme?.lowercased() ?? "") else { continue }
                let url = SearchURLIdentity.removingTrackers(from: hit.url)
                var identity = URLComponents(url: url, resolvingAgainstBaseURL: false)
                identity?.fragment = nil
                let host = identity?.host?.lowercased(); identity?.host = host
                let key = identity?.string ?? url.absoluteString
                scores[key, default: 0] += 1.0 / Double(61 + rank)
                if let previous = hits[key] {
                    let sources = previous.sources + hit.sources.filter { !previous.sources.contains($0) }
                    hits[key] = .init(title: previous.title, url: previous.url, snippet: previous.snippet.isEmpty ? hit.snippet : previous.snippet, sources: sources)
                } else { order.append(key); hits[key] = .init(title: hit.title, url: url, snippet: hit.snippet, sources: hit.sources) }
            }
        }
        let tieOrder = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($0.element, $0.offset) })
        order.sort { scores[$0] == scores[$1] ? tieOrder[$0]! < tieOrder[$1]! : scores[$0]! > scores[$1]! }
        return .init(hits: order.prefix(limit).compactMap { hits[$0] }, diagnostics: diagnostics)
    }
}

private struct NativeResearchSearch: ResearchSearchProvider {
    let session: URLSession
    let options: ResearchOptions
    func search(_ query: String, engine: BrowserSearch.Engine) async throws -> BrowserSearch.Result {
        try await BrowserSearch.search(query, engine: engine, session: session, options: options)
    }
}

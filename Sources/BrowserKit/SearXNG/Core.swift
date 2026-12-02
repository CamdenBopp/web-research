// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

protocol SearchEngine: Sendable {
    var descriptor: SearchEngineDescriptor { get }
    var requestTimeout: TimeInterval { get }
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse
}

protocol SearchPlugin: Sendable {
    var id: String { get }
    var name: String { get }
    func process(request: SearchRequest, response: inout SearchResponse)
}

struct PluginStore {
    let plugins: [SearchPlugin]

    func process(request: SearchRequest, response: inout SearchResponse) {
        for plugin in plugins {
            plugin.process(request: request, response: &response)
        }
    }
}

struct EngineRegistry {
    let engines: [String: SearchEngine]
    let shortcuts: [String: String]

    init(engines: [SearchEngine]) {
        var mapped: [String: SearchEngine] = [:]
        var shortcuts: [String: String] = [:]

        for engine in engines {
            mapped[engine.descriptor.id] = engine
            shortcuts[engine.descriptor.shortcut] = engine.descriptor.id
        }

        self.engines = mapped
        self.shortcuts = shortcuts
    }

    var descriptors: [SearchEngineDescriptor] {
        engines.values.map(\.descriptor).sorted { $0.name < $1.name }
    }

    func parseBangDirective(rawQuery: String) -> BangDirective? {
        let tokens = rawQuery.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return nil }

        var engineIDs: Set<String> = []
        var keptTokens: [Substring] = []

        for token in tokens {
            guard token.first == "!" else {
                keptTokens.append(token)
                continue
            }

            let bang = String(token.dropFirst()).lowercased()
            if let engineID = shortcuts[bang] {
                engineIDs.insert(engineID)
            } else {
                keptTokens.append(token)
            }
        }

        guard !engineIDs.isEmpty else { return nil }

        let stripped = keptTokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return BangDirective(engineIDs: engineIDs, strippedQuery: stripped)
    }

    func enginesForSearch(query: String, preferences: SearchPreferences) -> (requestQuery: String, engines: [SearchEngine]) {
        let bangDirective = parseBangDirective(rawQuery: query)
        let requestQuery = bangDirective?.strippedQuery.isEmpty == false ? bangDirective?.strippedQuery ?? query : query

        let selectedIDs: Set<String>
        if let bangDirective {
            selectedIDs = bangDirective.engineIDs
        } else {
            selectedIDs = preferences.enabledEngineIDs
        }

        let requestedCategory = preferences.category
        let resolved = engines.values.filter { engine in
            selectedIDs.contains(engine.descriptor.id)
                && (bangDirective != nil || engine.descriptor.categories.contains(requestedCategory))
        }
        .sorted { $0.descriptor.name < $1.descriptor.name }

        return (requestQuery, resolved)
    }
}

enum SearchCoordinatorError: LocalizedError {
    case emptyQuery
    case noEnginesEnabled

    var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Enter a query."
        case .noEnginesEnabled:
            return "No engines match the selected category and filters."
        }
    }
}

final class SearXNGClient: @unchecked Sendable {
    let registry: EngineRegistry
    let plugins: PluginStore
    let session: URLSession
    /// Wall-clock budget per engine. One slow engine must not stall the whole
    /// search — anything past this is cancelled and reported as a diagnostic.
    let engineTimeout: TimeInterval?

    init(registry: EngineRegistry, plugins: PluginStore, session: URLSession = .shared, engineTimeout: TimeInterval? = nil) {
        self.registry = registry
        self.plugins = plugins
        self.session = session
        self.engineTimeout = engineTimeout
    }

    var descriptors: [SearchEngineDescriptor] {
        registry.descriptors
    }

    var defaultEngineIDs: Set<String> {
        Set(descriptors.map(\.id))
    }

    func search(rawQuery: String, preferences: SearchPreferences, page: Int = 1) async throws -> SearchResponse {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SearchCoordinatorError.emptyQuery
        }

        let resolution = registry.enginesForSearch(query: trimmed, preferences: preferences)
        guard !resolution.engines.isEmpty else {
            throw SearchCoordinatorError.noEnginesEnabled
        }

        let request = SearchRequest(
            rawQuery: trimmed,
            query: resolution.requestQuery,
            page: page,
            preferences: preferences
        )

        var response = SearchResponse(
            query: request.query,
            enginesUsed: resolution.engines.map { $0.descriptor.name },
            results: [],
            answers: [],
            suggestions: [],
            diagnostics: []
        )

        await withTaskGroup(of: (String, Result<EngineSearchResponse, Error>).self) { group in
            for engine in resolution.engines {
                group.addTask { [engineTimeout] in
                    do {
                        let payload = try await withEngineTimeout(seconds: engineTimeout ?? engine.requestTimeout) {
                            try await engine.search(request: request, session: self.session)
                        }
                        return (engine.descriptor.id, .success(payload))
                    } catch {
                        return (engine.descriptor.id, .failure(error))
                    }
                }
            }

            for await (engineID, result) in group {
                switch result {
                case .success(let payload):
                    response.results.append(contentsOf: payload.results)
                    response.answers.append(contentsOf: payload.answers)
                    response.suggestions.append(contentsOf: payload.suggestions)
                    response.diagnostics.append(contentsOf: payload.diagnostics)
                case .failure(let error):
                    let engineName = registry.engines[engineID]?.descriptor.name ?? engineID
                    response.diagnostics.append("\(engineName): \(error.localizedDescription)")
                }
            }
        }

        plugins.process(request: request, response: &response)
        return response
    }
}

/// Races `operation` against a timeout. On timeout the operation's task is
/// cancelled (URLSession requests honour cancellation) and `URLError.timedOut`
/// is thrown so the engine shows up in diagnostics instead of stalling results.
func withEngineTimeout<T: Sendable>(
    seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw URLError(.timedOut)
        }
        guard let first = try await group.next() else { throw URLError(.timedOut) }
        group.cancelAll()
        return first
    }
}

/// Desktop Safari user agent — some endpoints (DuckDuckGo HTML, news feeds)
/// serve degraded or blocked responses to non-browser agents.
let searchBrowserUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Safari/605.1.15"

extension SearchEngine {
    var requestTimeout: TimeInterval { 5 }

    func jsonRequest<T: Decodable>(_ type: T.Type, url: URL, session: URLSession) async throws -> T {
        let data = try await rawRequest(url: url, session: session, userAgent: "WebPageCompatBackport/1.0", accept: "application/json")
        return try JSONDecoder().decode(T.self, from: data)
    }

    /// Fetches a text resource (HTML page, RSS/Atom feed) with a browser UA.
    func textRequest(url: URL, session: URLSession, accept: String = "text/html,application/xhtml+xml,application/xml") async throws -> String {
        let data = try await rawRequest(url: url, session: session, userAgent: searchBrowserUserAgent, accept: accept)
        return String(decoding: data, as: UTF8.self)
    }

    private func rawRequest(url: URL, session: URLSession, userAgent: String, accept: String) async throws -> Data {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = min(requestTimeout + 1, ResearchRequestContext.timeout)

        let (data, response) = try await URLSessionTransport(session: session).data(for: request, maximumBytes: ResearchRequestContext.maximumBytes)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else {
            let retry = http.value(forHTTPHeaderField: "Retry-After").map { "; Retry-After: \($0)" } ?? ""
            throw SearchProviderError.message("HTTP \(http.statusCode) from \(url.host ?? "provider")\(retry). No results retrieved.")
        }

        return data
    }

    func strippedHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
    }
}

extension SearXNGClient {
    static func makeDefault() -> SearXNGClient {
        let engines = SearchEngineCatalog.engines

        return SearXNGClient(
            registry: EngineRegistry(engines: engines),
            plugins: PluginStore(
                plugins: [
                    TrackerCleanupPlugin(),
                    DuplicateCollapsePlugin(),
                    SimpleScorePlugin()
                ]
            )
        )
    }
}

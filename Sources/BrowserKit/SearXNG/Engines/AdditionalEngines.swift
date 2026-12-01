// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import SwiftSoup

/// Providers shared by the browser, public CLI facade and model tool.
/// Generated search links are intentionally absent: every provider retrieves content.
enum SearchEngineCatalog {
    static var engines: [any SearchEngine] {
        [GoogleWebEngine(), BingWebEngine(), YahooWebEngine(), RedditEngine(),
         MastodonEngine(), GitHubEngine(), OpenverseEngine(), DuckDuckGoWebEngine(),
         DuckDuckGoInstantAnswerEngine(), WikipediaEngine(), HackerNewsEngine(),
         StackExchangeEngine(), GoogleNewsEngine(), ArXivEngine()]
    }
    static let toolChoices = ["auto", "google", "bing", "yahoo", "reddit", "mastodon", "github", "openverse", "duckduckgo", "instant", "wikipedia", "hackernews", "stackoverflow", "google_news", "arxiv"]
    static let bangs = ["google": "g", "bing": "b", "yahoo": "y", "reddit": "r", "mastodon": "m", "github": "gh", "openverse": "ov", "duckduckgo": "ddgw", "instant": "ddg", "wikipedia": "w", "hackernews": "hn", "stackoverflow": "se", "google_news": "gn", "arxiv": "ax"]

    static func directedQuery(_ query: String, engine: String?) throws -> String {
        guard let engine, engine != "auto" else { return query }
        guard let bang = bangs[engine] else { throw SearchProviderError.message("Unknown engine: \(engine). Choose \(toolChoices.joined(separator: ", ")).") }
        let registry = EngineRegistry(engines: engines)
        if registry.parseBangDirective(rawQuery: query) != nil {
            throw SearchProviderError.message("Use either the engine argument or query bangs, not both.")
        }
        return "!\(bang) \(query)"
    }
}

enum SearchProviderError: LocalizedError {
    case message(String)
    var errorDescription: String? { switch self { case .message(let text): return text } }
}

private func providerDescriptor(_ id: String, _ name: String, _ bang: String, categories: [SearchCategory] = [.general], time: Bool = false, summary: String) -> SearchEngineDescriptor {
    SearchEngineDescriptor(id: id, name: name, shortcut: bang, categories: Set(categories), paging: false, timeRangeSupport: time, summary: summary, officialAPI: nil)
}

private func hit(_ descriptor: SearchEngineDescriptor, title: String, url: URL, snippet: String, position: Int, date: Date? = nil) -> SearchResult {
    SearchResult(title: title, url: url, snippet: String(snippet.prefix(1800)), category: (descriptor.categories.contains(.general) ? .general : descriptor.categories.sorted { $0.rawValue < $1.rawValue }.first ?? .general),
                 engineIDs: [descriptor.id], engineNames: [descriptor.name], position: position, score: 0,
                 thumbnailURL: nil, metadata: descriptor.name, publishedAt: date)
}

private func isoDate(_ value: String) -> Date? {
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return parser.date(from: value) ?? ISO8601DateFormatter().date(from: value)
}

private func feedDate(_ value: String) -> Date? {
    if let date = isoDate(value) { return date }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    return formatter.date(from: value)
}

private func htmlText(_ value: String) -> String { (try? SwiftSoup.parse(value).text()) ?? "" }

private func webURL(_ raw: String, base: String) -> URL? {
    guard let url = URL(string: raw, relativeTo: URL(string: base))?.absoluteURL,
          ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else { return nil }
    return url
}

struct GoogleWebEngine: SearchEngine {
    let descriptor = providerDescriptor("google-web", "Google", "g", summary: "Google organic results; may require JavaScript or present a challenge.")
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [.init(name: "q", value: request.query), .init(name: "num", value: String(request.preferences.resultsPerEngine)), .init(name: "gbv", value: "1")]
        return try parse(html: await textRequest(url: components.url!, session: session), request: request)
    }
    func parse(html: String, request: SearchRequest) throws -> EngineSearchResponse {
        let document = try SwiftSoup.parse(html, "https://www.google.com")
        var results: [SearchResult] = []
        var seen: Set<String> = []
        for heading in try document.select("a h3") {
            var node = heading.parent()
            while node != nil, node?.tagName() != "a" { node = node?.parent() }
            guard let anchor = node else { continue }
            let href = try anchor.attr("href")
            var destination = webURL(href, base: "https://www.google.com")
            if let url = destination, url.host == "www.google.com", url.path == "/url" {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                destination = items.first(where: { $0.name == "q" || $0.name == "url" }).flatMap { $0.value }.flatMap { webURL($0, base: "https://www.google.com") }
            }
            guard let url = destination, !(url.host ?? "").hasSuffix("google.com"), seen.insert(url.absoluteString).inserted else { continue }
            let title = try heading.text()
            var container = anchor.parent()
            for _ in 0..<4 {
                guard let candidate = container else { break }
                if try !candidate.select(".VwiC3b, .IsZvec, .BNeawe").isEmpty() { break }
                container = candidate.parent()
            }
            let snippet = try container?.select(".VwiC3b, .IsZvec, .BNeawe").text() ?? ""
            results.append(hit(descriptor, title: title, url: url, snippet: snippet, position: results.count + 1))
            if results.count >= request.preferences.resultsPerEngine { break }
        }
        let diagnostics = results.isEmpty ? ["Google: no organic results retrieved; the page may require JavaScript, consent, or a bot challenge. Try another engine; this is not evidence of no matching pages."] : []
        return EngineSearchResponse(results: results, diagnostics: diagnostics + recencyWarning(request, provider: "Google"))
    }
}

struct BingWebEngine: SearchEngine {
    let descriptor = providerDescriptor("bing-web", "Bing", "b", summary: "Bing organic search via its RSS feed.")
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://www.bing.com/search")!
        components.queryItems = [.init(name: "q", value: request.query), .init(name: "format", value: "rss")]
        let text = try await textRequest(url: components.url!, session: session)
        return parse(data: Data(text.utf8), request: request)
    }
    func parse(data: Data, request: SearchRequest) -> EngineSearchResponse {
        let results = MiniFeedParser().parse(data: data).prefix(request.preferences.resultsPerEngine).compactMap { item -> SearchResult? in
            guard let url = webURL(item.link, base: "https://www.bing.com"), !item.title.isEmpty else { return nil }
            return hit(descriptor, title: item.title, url: url, snippet: item.summary, position: 1, date: feedDate(item.date))
        }.enumerated().map { index, result in var result = result; result.position = index + 1; return result }
        return EngineSearchResponse(results: results, diagnostics: (results.isEmpty ? ["Bing: no results retrieved from the search feed."] : []) + recencyWarning(request, provider: "Bing"))
    }
}

struct YahooWebEngine: SearchEngine {
    let descriptor = providerDescriptor("yahoo-web", "Yahoo", "y", summary: "Yahoo organic HTML search results.")
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://search.yahoo.com/search")!
        components.queryItems = [.init(name: "p", value: request.query)]
        return try parse(html: await textRequest(url: components.url!, session: session), request: request)
    }
    func parse(html: String, request: SearchRequest) throws -> EngineSearchResponse {
        let document = try SwiftSoup.parse(html)
        var results: [SearchResult] = []
        var seen: Set<String> = []
        for block in try document.select("#web .algo, #web .dd.algo") {
            guard let heading = try block.select("h3").first() else { continue }
            var candidate = try heading.select("a").first() ?? heading.parent()
            while candidate != nil, candidate?.tagName() != "a" { candidate = candidate?.parent() }
            guard let anchor = candidate else { continue }
            let href = try anchor.attr("href")
            var destination = webURL(href, base: "https://search.yahoo.com")
            if let url = destination, url.host == "r.search.yahoo.com",
               let range = url.absoluteString.range(of: "/RU="),
               let end = url.absoluteString.range(of: "/RK=", range: range.upperBound..<url.absoluteString.endIndex) {
                let encoded = String(url.absoluteString[range.upperBound..<end.lowerBound])
                destination = encoded.removingPercentEncoding.flatMap { webURL($0, base: "https://search.yahoo.com") }
            }
            guard let url = destination, !(url.host ?? "").hasSuffix("yahoo.com"), seen.insert(url.absoluteString).inserted else { continue }
            results.append(hit(descriptor, title: try heading.text(), url: url, snippet: try block.select(".compText, .compText p").text(), position: results.count + 1))
            if results.count >= request.preferences.resultsPerEngine { break }
        }
        return EngineSearchResponse(results: results, diagnostics: (results.isEmpty ? ["Yahoo: no organic results retrieved; response may be blocked or its format may have changed."] : []) + recencyWarning(request, provider: "Yahoo"))
    }
}

private func recencyWarning(_ request: SearchRequest, provider: String) -> [String] {
    request.preferences.timeRange == nil ? [] : ["\(provider): this endpoint does not enforce the requested recency filter. Verify dates on the source pages."]
}

struct RedditEngine: SearchEngine {
    let descriptor = providerDescriptor("reddit", "Reddit", "r", categories: [.general, .news], time: true, summary: "Reddit posts via public Atom feeds. Use r/Subreddit to scope a community.")
    func searchURL(request: SearchRequest) -> URL {
        var query = request.query
        var subreddit: String?
        if let range = query.range(of: #"(?i)(?:^|\s)(?:/?r/|subreddit:)([a-z0-9_]+)(?=\s|$)"#, options: .regularExpression) {
            let token = String(query[range]).trimmingCharacters(in: .whitespaces)
            subreddit = token.split(separator: "/").last.map(String.init)
            if token.lowercased().hasPrefix("subreddit:") { subreddit = String(token.dropFirst(10)) }
            query.removeSubrange(range)
        }
        query = query.replacingOccurrences(of: "site:reddit.com", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = subreddit.map { "/r/\($0)" } ?? ""
        let listing = query.isEmpty && subreddit != nil
        var components = URLComponents(string: "https://www.reddit.com\(prefix)\(listing ? "/top/.rss" : "/search.rss")")!
        var items: [URLQueryItem] = [.init(name: "limit", value: String(request.preferences.resultsPerEngine)), .init(name: "t", value: request.preferences.timeRange?.rawValue ?? "all")]
        if !listing {
            items += [.init(name: "q", value: query), .init(name: "sort", value: request.preferences.timeRange == nil ? "relevance" : "new")]
            if subreddit != nil { items.append(.init(name: "restrict_sr", value: "on")) }
        }
        components.queryItems = items
        return components.url!
    }
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        let text = try await textRequest(url: searchURL(request: request), session: session, accept: "application/atom+xml,application/xml")
        return parse(data: Data(text.utf8), request: request)
    }
    func parse(data: Data, request: SearchRequest) -> EngineSearchResponse {
        let results = MiniFeedParser().parse(data: data).compactMap { item -> SearchResult? in
            guard let url = webURL(item.link, base: "https://www.reddit.com"),
                  let host = url.host, host == "reddit.com" || host.hasSuffix(".reddit.com"), url.path.contains("/comments/") else { return nil }
            let date = feedDate(item.date)
            if let cutoff = request.preferences.timeRange?.cutoffDate, let date, date < cutoff { return nil }
            return hit(descriptor, title: item.title, url: url, snippet: (item.authors + [item.summary]).joined(separator: " · "), position: 1, date: date)
        }.prefix(request.preferences.resultsPerEngine).enumerated().map { index, result in var result = result; result.position = index + 1; return result }
        return EngineSearchResponse(results: Array(results), diagnostics: results.isEmpty ? ["Reddit: no matching posts retrieved from the public feed; it may be empty or access may be limited. Preserve Reddit-only restrictions when retrying."] : [])
    }
}

struct GitHubEngine: SearchEngine {
    let descriptor = providerDescriptor("github", "GitHub", "gh", time: true, summary: "Public repository search via GitHub REST API, not code search. Recency filters repository updates.")
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var query = request.query
        if let cutoff = request.preferences.timeRange?.cutoffDate {
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withFullDate]
            query += " pushed:>=\(formatter.string(from: cutoff))"
        }
        var components = URLComponents(string: "https://api.github.com/search/repositories")!
        components.queryItems = [.init(name: "q", value: query), .init(name: "per_page", value: String(request.preferences.resultsPerEngine)), .init(name: "page", value: String(request.page))]
        let payload = try await jsonRequest(Payload.self, url: components.url!, session: session)
        return response(payload: payload)
    }
    struct Payload: Decodable {
        struct Repository: Decodable { let full_name: String; let html_url: String; let description: String?; let language: String?; let stargazers_count: Int; let pushed_at: String? }
        let items: [Repository]
        let incomplete_results: Bool
    }
    func response(payload: Payload) -> EngineSearchResponse {
        let results = payload.items.enumerated().compactMap { index, item -> SearchResult? in
            guard let url = webURL(item.html_url, base: "https://github.com"), url.host == "github.com" else { return nil }
            return hit(descriptor, title: item.full_name, url: url, snippet: [item.description, item.language, "\(item.stargazers_count) stars", item.pushed_at.map { "Last push: \($0) (not publication date)" }].compactMap { $0 }.joined(separator: " · "), position: index + 1)
        }
        return EngineSearchResponse(results: results, diagnostics: payload.incomplete_results ? ["GitHub: search timed out; results are incomplete."] : [])
    }
}

struct MastodonEngine: SearchEngine {
    let descriptor = providerDescriptor("mastodon", "Mastodon", "m", categories: [.general, .news], time: true, summary: "Public hashtag timeline on mastodon.social. Not federated full-text search; use one hashtag, e.g. !m swift.")
    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        let tag = request.query.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard !tag.isEmpty, tag.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.union(.init(charactersIn: "_")).contains($0) }) else {
            return EngineSearchResponse(diagnostics: ["Mastodon: unauthenticated access supports a single hashtag (e.g. !m swift), not arbitrary full-text post search."])
        }
        var components = URLComponents(string: "https://mastodon.social/api/v1/timelines/tag/\(tag)")!
        components.queryItems = [.init(name: "limit", value: String(request.preferences.resultsPerEngine))]
        let statuses = try await jsonRequest([Status].self, url: components.url!, session: session)
        return response(statuses: statuses, request: request)
    }
    struct Status: Decodable {
        struct Account: Decodable { let acct: String }
        let url: String?; let content: String; let created_at: String; let account: Account
    }
    func response(statuses: [Status], request: SearchRequest) -> EngineSearchResponse {
        let results = statuses.enumerated().compactMap { index, item -> SearchResult? in
            guard let raw = item.url, let url = webURL(raw, base: "https://mastodon.social") else { return nil }
            let date = isoDate(item.created_at)
            if let cutoff = request.preferences.timeRange?.cutoffDate, let date, date < cutoff { return nil }
            let text = htmlText(item.content)
            return hit(descriptor, title: "@\(item.account.acct): \(String(text.prefix(100)))", url: url, snippet: text, position: index + 1, date: date)
        }
        return EngineSearchResponse(results: results, diagnostics: ["Mastodon: hashtag posts visible to mastodon.social only; not exhaustive across the federation."])
    }
}

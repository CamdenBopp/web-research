// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

struct SearchLinkEngine: SearchEngine {
    let descriptor: SearchEngineDescriptor
    let baseURL: String
    let queryParameter: String
    let extraQueryItems: [URLQueryItem]
    let resultCategory: SearchCategory

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        guard let url = searchURL(for: request.query) else {
            return EngineSearchResponse(diagnostics: ["\(descriptor.name): failed to generate search URL"])
        }

        let result = SearchResult(
            title: "\(descriptor.name) search for \"\(request.query)\"",
            url: url,
            snippet: "Generated outbound search URL. Open this to run the query on \(descriptor.name).",
            category: resultCategory,
            engineIDs: [descriptor.id],
            engineNames: [descriptor.name],
            position: 1,
            score: 0,
            thumbnailURL: nil,
            metadata: "Generated link",
            isGeneratedSearchLink: true
        )

        return EngineSearchResponse(results: [result])
    }

    private func searchURL(for query: String) -> URL? {
        guard var components = URLComponents(string: baseURL) else { return nil }
        components.queryItems = [URLQueryItem(name: queryParameter, value: query)] + extraQueryItems
        return components.url
    }
}

struct GoogleSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "google-link",
            name: "Google",
            shortcut: "g",
            categories: [.general],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a Google search URL for the current query.",
            officialAPI: URL(string: "https://www.google.com/")
        ),
        baseURL: "https://www.google.com/search",
        queryParameter: "q",
        extraQueryItems: [],
        resultCategory: .general
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        try await engine.search(request: request, session: session)
    }
}

struct BingSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "bing-link",
            name: "Bing",
            shortcut: "b",
            categories: [.general],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a Bing search URL for the current query.",
            officialAPI: URL(string: "https://www.bing.com/")
        ),
        baseURL: "https://www.bing.com/search",
        queryParameter: "q",
        extraQueryItems: [],
        resultCategory: .general
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        try await engine.search(request: request, session: session)
    }
}

struct YahooSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "yahoo-link",
            name: "Yahoo",
            shortcut: "y",
            categories: [.general],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a Yahoo search URL for the current query.",
            officialAPI: URL(string: "https://search.yahoo.com/")
        ),
        baseURL: "https://search.yahoo.com/search",
        queryParameter: "p",
        extraQueryItems: [],
        resultCategory: .general
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        try await engine.search(request: request, session: session)
    }
}

struct RedditSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "reddit-link",
            name: "Reddit",
            shortcut: "r",
            categories: [.general, .news],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a Reddit search URL for the current query.",
            officialAPI: URL(string: "https://www.reddit.com/")
        ),
        baseURL: "https://www.reddit.com/search/",
        queryParameter: "q",
        extraQueryItems: [URLQueryItem(name: "sort", value: "relevance")],
        resultCategory: .general
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        try await engine.search(request: request, session: session)
    }
}

struct MastodonSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "mastodon-link",
            name: "Mastodon",
            shortcut: "m",
            categories: [.general, .news],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a Mastodon tag and search URL for the current query.",
            officialAPI: URL(string: "https://mastodon.social/")
        ),
        baseURL: "https://mastodon.social/tags/",
        queryParameter: "q",
        extraQueryItems: [],
        resultCategory: .news
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        let trimmed = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !trimmed.contains(" "), let hashtagURL = hashtagURL(for: trimmed) {
            let result = SearchResult(
                title: "Mastodon tag for \"\(trimmed)\"",
                url: hashtagURL,
                snippet: "Generated Mastodon hashtag URL for the current query.",
                category: .news,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: 1,
                score: 0,
                thumbnailURL: nil,
                metadata: "Generated link",
                isGeneratedSearchLink: true
            )
            return EngineSearchResponse(results: [result])
        }

        return try await searchEngineFallback(request: request, session: session)
    }

    private func searchEngineFallback(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        let fallback = SearchLinkEngine(
            descriptor: descriptor,
            baseURL: "https://mastodon.social/search",
            queryParameter: "q",
            extraQueryItems: [],
            resultCategory: .news
        )
        return try await fallback.search(request: request, session: session)
    }

    private func hashtagURL(for query: String) -> URL? {
        let sanitized = query
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
        guard !sanitized.isEmpty else { return nil }
        return URL(string: "https://mastodon.social/tags/\(sanitized)")
    }
}

struct GitHubSearchLinkEngine: SearchEngine {
    private let engine = SearchLinkEngine(
        descriptor: SearchEngineDescriptor(
            id: "github-link",
            name: "GitHub",
            shortcut: "gh",
            categories: [.general],
            paging: true,
            timeRangeSupport: false,
            summary: "Generates a GitHub repository/code search URL for the current query.",
            officialAPI: URL(string: "https://github.com/")
        ),
        baseURL: "https://github.com/search",
        queryParameter: "q",
        extraQueryItems: [URLQueryItem(name: "type", value: "repositories")],
        resultCategory: .general
    )

    var descriptor: SearchEngineDescriptor { engine.descriptor }

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        try await engine.search(request: request, session: session)
    }
}

struct WikipediaEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "wikipedia",
        name: "Wikipedia",
        shortcut: "w",
        categories: [.general, .academic],
        paging: true,
        timeRangeSupport: false,
        summary: "Wikipedia full-text search via MediaWiki API.",
        officialAPI: URL(string: "https://www.mediawiki.org/wiki/API:Search")
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
        components.queryItems = [
            URLQueryItem(name: "action", value: "query"),
            URLQueryItem(name: "list", value: "search"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "utf8", value: "1"),
            URLQueryItem(name: "srsearch", value: request.query),
            URLQueryItem(name: "srlimit", value: String(request.preferences.resultsPerEngine)),
            URLQueryItem(name: "sroffset", value: String(max(0, request.page - 1) * request.preferences.resultsPerEngine))
        ]

        let payload = try await jsonRequest(WikipediaResponse.self, url: components.url!, session: session)
        var response = EngineSearchResponse()

        response.results = payload.query.search.enumerated().map { offset, item in
            SearchResult(
                title: item.title,
                url: URL(string: "https://en.wikipedia.org/?curid=\(item.pageid)"),
                snippet: strippedHTML(item.snippet),
                category: .general,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: nil,
                metadata: "Wikipedia"
            )
        }

        if let suggestion = payload.query.searchinfo?.suggestion, !suggestion.isEmpty {
            response.suggestions = [SearchSuggestion(value: suggestion, source: descriptor.name)]
        }

        return response
    }
}

struct DuckDuckGoInstantAnswerEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "duckduckgo-instant",
        name: "DuckDuckGo Instant Answer",
        shortcut: "ddg",
        categories: [.general, .answers],
        paging: false,
        timeRangeSupport: false,
        summary: "Instant answers and zero-click results.",
        officialAPI: URL(string: "https://duckduckgo.com/api")
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://api.duckduckgo.com/")!
        components.queryItems = [
            URLQueryItem(name: "q", value: request.query),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "no_html", value: "1"),
            URLQueryItem(name: "skip_disambig", value: "1"),
            URLQueryItem(name: "no_redirect", value: "1")
        ]

        let payload = try await jsonRequest(DuckDuckGoResponse.self, url: components.url!, session: session)
        var response = EngineSearchResponse()

        if !payload.abstractText.isEmpty {
            response.answers.append(
                SearchAnswer(
                    title: payload.heading.isEmpty ? "Instant Answer" : payload.heading,
                    body: payload.abstractText,
                    source: descriptor.name,
                    url: URL(string: payload.abstractURL)
                )
            )
        }

        let relatedTopics = payload.relatedTopics.flatMap(\.flattened).prefix(request.preferences.resultsPerEngine)
        response.results = relatedTopics.enumerated().compactMap { offset, topic in
            guard let url = URL(string: topic.firstURL), !topic.text.isEmpty else { return nil }
            return SearchResult(
                title: topic.text.components(separatedBy: " - ").first ?? topic.text,
                url: url,
                snippet: topic.text,
                category: .answers,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: nil,
                metadata: "DuckDuckGo"
            )
        }

        return response
    }
}

struct HackerNewsEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "hacker-news",
        name: "Hacker News",
        shortcut: "hn",
        categories: [.general, .news],
        paging: true,
        timeRangeSupport: true,
        summary: "Hacker News search via Algolia.",
        officialAPI: URL(string: "https://hn.algolia.com/api")
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://hn.algolia.com/api/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "query", value: request.query),
            URLQueryItem(name: "hitsPerPage", value: String(request.preferences.resultsPerEngine)),
            URLQueryItem(name: "page", value: String(max(0, request.page - 1)))
        ]
        if let timeRange = request.preferences.timeRange {
            let cutoff = Int(timeRange.cutoffDate.timeIntervalSince1970)
            components.queryItems?.append(URLQueryItem(name: "numericFilters", value: "created_at_i>\(cutoff)"))
        }

        let payload = try await jsonRequest(HackerNewsResponse.self, url: components.url!, session: session)

        return EngineSearchResponse(
            results: payload.hits.enumerated().compactMap { offset, hit in
                let title = hit.title ?? hit.storyTitle ?? hit.url ?? "Untitled"
                let target = hit.url ?? hit.storyURL ?? "https://news.ycombinator.com/item?id=\(hit.objectID)"
                guard let url = URL(string: target) else { return nil }

                return SearchResult(
                    title: title,
                    url: url,
                    snippet: hit.storyText ?? hit.commentText ?? "Points: \(hit.points ?? 0) · Comments: \(hit.numComments ?? 0)",
                    category: .news,
                    engineIDs: [descriptor.id],
                    engineNames: [descriptor.name],
                    position: offset + 1,
                    score: 0,
                    thumbnailURL: nil,
                    metadata: "Hacker News",
                    publishedAt: hit.createdAtI.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                )
            }
        )
    }
}

struct StackExchangeEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "stackexchange",
        name: "Stack Exchange",
        shortcut: "se",
        categories: [.general],
        paging: true,
        timeRangeSupport: true,
        summary: "Stack Overflow relevance search.",
        officialAPI: URL(string: "https://api.stackexchange.com/")
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://api.stackexchange.com/2.3/search/advanced")!
        components.queryItems = [
            URLQueryItem(name: "order", value: "desc"),
            URLQueryItem(name: "sort", value: "relevance"),
            URLQueryItem(name: "q", value: request.query),
            URLQueryItem(name: "site", value: "stackoverflow"),
            URLQueryItem(name: "pagesize", value: String(request.preferences.resultsPerEngine)),
            URLQueryItem(name: "page", value: String(request.page))
        ]
        if let timeRange = request.preferences.timeRange {
            let cutoff = Int(timeRange.cutoffDate.timeIntervalSince1970)
            components.queryItems?.append(URLQueryItem(name: "fromdate", value: String(cutoff)))
        }

        let payload = try await jsonRequest(StackExchangeResponse.self, url: components.url!, session: session)
        let results: [SearchResult] = payload.items.enumerated().compactMap { offset, item in
            guard let url = URL(string: item.link) else { return nil }
            let tags = item.tags.prefix(3).joined(separator: ", ")
            let snippet = "Score \(item.score) · \(item.answerCount) answers · \(tags)"

            return SearchResult(
                title: strippedHTML(item.title),
                url: url,
                snippet: snippet,
                category: .general,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: nil,
                metadata: "Stack Overflow"
            )
        }

        return EngineSearchResponse(results: results)
    }
}

struct OpenverseEngine: SearchEngine {
    // This public API is often slower than HTML/feed providers.
    var requestTimeout: TimeInterval { 12 }
    let descriptor = SearchEngineDescriptor(
        id: "openverse",
        name: "Openverse",
        shortcut: "ov",
        categories: [.images],
        paging: true,
        timeRangeSupport: false,
        summary: "Openly licensed image search.",
        officialAPI: URL(string: "https://api.openverse.org/v1/images/")
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://api.openverse.org/v1/images/")!
        components.queryItems = [
            URLQueryItem(name: "q", value: request.query),
            URLQueryItem(name: "page", value: String(request.page)),
            URLQueryItem(name: "page_size", value: String(request.preferences.resultsPerEngine))
        ]

        let payload = try await jsonRequest(OpenverseResponse.self, url: components.url!, session: session)
        let results: [SearchResult] = payload.results.enumerated().compactMap { offset, item in
            guard let url = URL(string: item.foreignLandingURL ?? item.url) else { return nil }

            return SearchResult(
                title: item.title.isEmpty ? "Untitled image" : item.title,
                url: url,
                snippet: [item.creator, item.license, item.source].compactMap { $0 }.joined(separator: " · "),
                category: .images,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: URL(string: item.thumbnail),
                metadata: "Openverse"
            )
        }

        return EngineSearchResponse(results: results)
    }
}

private struct WikipediaResponse: Decodable {
    struct Query: Decodable {
        struct SearchItem: Decodable {
            let title: String
            let pageid: Int
            let snippet: String
        }

        struct SearchInfo: Decodable {
            let suggestion: String?
        }

        let search: [SearchItem]
        let searchinfo: SearchInfo?
    }

    let query: Query
}

private struct DuckDuckGoResponse: Decodable {
    struct Topic: Decodable {
        let text: String?
        let firstURL: String?
        let topics: [Topic]?

        enum CodingKeys: String, CodingKey {
            case text = "Text"
            case firstURL = "FirstURL"
            case topics = "Topics"
        }

        var flattened: [FlattenedTopic] {
            if let topics {
                return topics.flatMap(\.flattened)
            }
            guard let text, let firstURL else { return [] }
            return [FlattenedTopic(text: text, firstURL: firstURL)]
        }
    }

    struct FlattenedTopic {
        let text: String
        let firstURL: String
    }

    let heading: String
    let abstractText: String
    let abstractURL: String
    let relatedTopics: [Topic]

    enum CodingKeys: String, CodingKey {
        case heading = "Heading"
        case abstractText = "AbstractText"
        case abstractURL = "AbstractURL"
        case relatedTopics = "RelatedTopics"
    }
}

private struct HackerNewsResponse: Decodable {
    struct Hit: Decodable {
        let objectID: String
        let title: String?
        let storyTitle: String?
        let storyText: String?
        let commentText: String?
        let url: String?
        let storyURL: String?
        let points: Int?
        let numComments: Int?
        let createdAtI: Int?

        enum CodingKeys: String, CodingKey {
            case objectID
            case title
            case storyTitle = "story_title"
            case storyText = "story_text"
            case commentText = "comment_text"
            case url
            case storyURL = "story_url"
            case points
            case numComments = "num_comments"
            case createdAtI = "created_at_i"
        }
    }

    let hits: [Hit]
}

private struct StackExchangeResponse: Decodable {
    struct Item: Decodable {
        let tags: [String]
        let title: String
        let link: String
        let score: Int
        let answerCount: Int

        enum CodingKeys: String, CodingKey {
            case tags
            case title
            case link
            case score
            case answerCount = "answer_count"
        }
    }

    let items: [Item]
}

private struct OpenverseResponse: Decodable {
    struct Item: Decodable {
        let title: String
        let url: String
        let thumbnail: String
        let creator: String?
        let license: String?
        let source: String?
        let foreignLandingURL: String?

        enum CodingKeys: String, CodingKey {
            case title
            case url
            case thumbnail
            case creator
            case license
            case source
            case foreignLandingURL = "foreign_landing_url"
        }
    }

    let results: [Item]
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Public, model-independent search facade. Hosts authorize the selected engine
/// and query before calling this API. No result pages are prefetched or opened.
public enum BrowserSearch {
    public enum Engine: String, Codable, CaseIterable, Sendable {
        case web, wikipedia, news, academic, google, bing, yahoo, reddit, mastodon, github, openverse, instant, hackernews, stackoverflow
        public var destination: String {
            switch self {
            case .web: return "DuckDuckGo (html.duckduckgo.com)"
            case .wikipedia: return "Wikipedia (en.wikipedia.org)"
            case .news: return "Google News (news.google.com)"
            case .academic: return "arXiv (export.arxiv.org)"
            case .google: return "Google (www.google.com)"
            case .bing: return "Bing (www.bing.com)"
            case .yahoo: return "Yahoo (search.yahoo.com)"
            case .reddit: return "Reddit public feeds (www.reddit.com)"
            case .mastodon: return "Mastodon hashtag timeline (mastodon.social)"
            case .github: return "GitHub repositories (api.github.com)"
            case .openverse: return "Openverse images (api.openverse.org)"
            case .instant: return "DuckDuckGo instant answers (api.duckduckgo.com)"
            case .hackernews: return "Hacker News (hn.algolia.com)"
            case .stackoverflow: return "Stack Overflow (api.stackexchange.com)"
            }
        }
    }
    public struct Hit: Sendable {
        public let title: String
        public let url: URL
        public let snippet: String
        public let sources: [String]
    }
    public struct Result: Sendable {
        public let hits: [Hit]
        public let diagnostics: [String]
    }
    public static func search(_ query: String, engine: Engine = .web, session: URLSession = .shared) async throws -> Result {
        let selected: any SearchEngine
        let category: SearchCategory
        switch engine {
        case .web: selected = DuckDuckGoWebEngine(); category = .general
        case .wikipedia: selected = WikipediaEngine(); category = .general
        case .news: selected = GoogleNewsEngine(); category = .news
        case .academic: selected = ArXivEngine(); category = .academic
        case .google: selected = GoogleWebEngine(); category = .general
        case .bing: selected = BingWebEngine(); category = .general
        case .yahoo: selected = YahooWebEngine(); category = .general
        case .reddit: selected = RedditEngine(); category = .general
        case .mastodon: selected = MastodonEngine(); category = .general
        case .github: selected = GitHubEngine(); category = .general
        case .openverse: selected = OpenverseEngine(); category = .images
        case .instant: selected = DuckDuckGoInstantAnswerEngine(); category = .general
        case .hackernews: selected = HackerNewsEngine(); category = .general
        case .stackoverflow: selected = StackExchangeEngine(); category = .general
        }
        let client = SearXNGClient(registry: EngineRegistry(engines: [selected]), plugins: PluginStore(plugins: [TrackerCleanupPlugin(), DuplicateCollapsePlugin(), SimpleScorePlugin()]), session: session)
        var preferences = SearchPreferences.default(engineIDs: [selected.descriptor.id])
        preferences.category = category
        let result = try await client.search(rawQuery: query, preferences: preferences)
        return Result(hits: result.results.compactMap { item in
            guard let url = item.url, !item.isGeneratedSearchLink else { return nil }
            return Hit(title: item.title, url: url, snippet: item.snippet, sources: item.engineNames)
        }, diagnostics: result.diagnostics)
    }
}

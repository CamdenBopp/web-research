// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

enum SearchCategory: String, CaseIterable, Identifiable, Codable {
    case general
    case news
    case images
    case answers
    case academic

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "General"
        case .news: return "News"
        case .images: return "Images"
        case .answers: return "Answers"
        case .academic: return "Academic"
        }
    }
}

enum SearchSafeSearch: Int, CaseIterable, Identifiable, Codable {
    case off = 0
    case moderate = 1
    case strict = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .moderate: return "Moderate"
        case .strict: return "Strict"
        }
    }
}

enum SearchTimeRange: String, CaseIterable, Identifiable, Codable {
    case day
    case week
    case month
    case year

    var id: String { rawValue }

    var seconds: TimeInterval {
        switch self {
        case .day: return 86_400
        case .week: return 7 * 86_400
        case .month: return 30 * 86_400
        case .year: return 365 * 86_400
        }
    }

    var cutoffDate: Date { Date(timeIntervalSinceNow: -seconds) }

    /// DuckDuckGo `df` query parameter value.
    var ddgParameter: String {
        switch self {
        case .day: return "d"
        case .week: return "w"
        case .month: return "m"
        case .year: return "y"
        }
    }

    /// Google News `when:` query operator value.
    var googleNewsWhen: String {
        switch self {
        case .day: return "1d"
        case .week: return "7d"
        case .month: return "30d"
        case .year: return "365d"
        }
    }
}

struct SearchPreferences: Codable {
    var category: SearchCategory
    var locale: String
    var safeSearch: SearchSafeSearch
    var timeRange: SearchTimeRange?
    var enabledEngineIDs: Set<String>
    var resultsPerEngine: Int

    static func `default`(engineIDs: Set<String>) -> SearchPreferences {
        SearchPreferences(
            category: .general,
            locale: Locale.current.identifier,
            safeSearch: .moderate,
            timeRange: nil,
            enabledEngineIDs: engineIDs,
            resultsPerEngine: 8
        )
    }
}

struct SearchRequest {
    let rawQuery: String
    let query: String
    let page: Int
    let preferences: SearchPreferences
}

struct SearchAnswer: Identifiable, Hashable {
    let id = UUID()
    let title: String
    let body: String
    let source: String
    let url: URL?
}

struct SearchSuggestion: Identifiable, Hashable {
    let id = UUID()
    let value: String
    let source: String
}

struct SearchResult: Identifiable, Hashable {
    let id = UUID()
    var title: String
    var url: URL?
    var snippet: String
    var category: SearchCategory
    var engineIDs: Set<String>
    var engineNames: [String]
    var position: Int
    var score: Double
    var thumbnailURL: URL?
    var metadata: String
    var isGeneratedSearchLink: Bool = false
    /// Publication date when the engine provides one (news, HN, arXiv).
    var publishedAt: Date? = nil
    /// The originating publisher's domain when `url` is an aggregator/index
    /// link (e.g. Google News redirects) — used for favicons and display.
    var publisherDomain: String? = nil
    /// True when `url` cannot be fetched directly (JS interstitial or
    /// aggregator redirect) and the content must be found another way.
    var isIndexOnlyLink: Bool = false

    var hostDisplay: String {
        publisherDomain ?? url?.host ?? "local"
    }

    var engineDisplay: String {
        engineNames.joined(separator: ", ")
    }
}

struct SearchResponse {
    var query: String
    var enginesUsed: [String]
    var results: [SearchResult]
    var answers: [SearchAnswer]
    var suggestions: [SearchSuggestion]
    var diagnostics: [String]

    var markdownLinks: String {
        results.compactMap { result in
            guard let url = result.url else { return nil }
            let title = result.title.replacingOccurrences(of: "]", with: "\\]")
            let suffix = result.isGeneratedSearchLink ? " _(generated search link)_" : ""
            return "- [\(title)](\(url.absoluteString))\(suffix)"
        }
        .joined(separator: "\n")
    }
}

struct EngineSearchResponse {
    var results: [SearchResult] = []
    var answers: [SearchAnswer] = []
    var suggestions: [SearchSuggestion] = []
    var diagnostics: [String] = []
}

struct SearchEngineDescriptor: Identifiable, Hashable {
    let id: String
    let name: String
    let shortcut: String
    let categories: Set<SearchCategory>
    let paging: Bool
    let timeRangeSupport: Bool
    let summary: String
    let officialAPI: URL?
}

struct BangDirective {
    let engineIDs: Set<String>
    let strippedQuery: String
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Keep content-bearing query parameters and their exact encoding/order.
/// Generic names such as `ref` and `source` are not reliably trackers.
enum SearchURLIdentity {
    static func removingTrackers(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.percentEncodedQuery else { return url }
        let parts = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = parts.filter { part in
            let encodedName = String(part.prefix(while: { $0 != "=" }))
            let name = (encodedName.removingPercentEncoding ?? encodedName).lowercased()
            return !(name == "utm" || name.hasPrefix("utm_") ||
                     ["fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid"].contains(name))
        }
        guard kept.count != parts.count else { return url }
        components.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return components.url ?? url
    }
}

struct TrackerCleanupPlugin: SearchPlugin {
    let id = "tracker-cleanup"
    let name = "Tracker URL remover"

    func process(request: SearchRequest, response: inout SearchResponse) {
        response.results = response.results.map { result in
            var result = result
            if let url = result.url { result.url = SearchURLIdentity.removingTrackers(from: url) }
            return result
        }
    }
}

struct DuplicateCollapsePlugin: SearchPlugin {
    let id = "duplicate-collapse"
    let name = "Duplicate collapse"

    func process(request: SearchRequest, response: inout SearchResponse) {
        var grouped: [String: SearchResult] = [:]

        for result in response.results {
            let key = canonicalKey(for: result)
            guard var existing = grouped[key] else {
                grouped[key] = result
                continue
            }

            existing.engineIDs.formUnion(result.engineIDs)
            existing.engineNames = Array(Set(existing.engineNames + result.engineNames)).sorted()

            if result.snippet.count > existing.snippet.count {
                existing.snippet = result.snippet
            }
            if existing.thumbnailURL == nil {
                existing.thumbnailURL = result.thumbnailURL
            }
            if existing.metadata.isEmpty {
                existing.metadata = result.metadata
            }
            if existing.publishedAt == nil {
                existing.publishedAt = result.publishedAt
            }
            if existing.publisherDomain == nil {
                existing.publisherDomain = result.publisherDomain
            }
            existing.position = min(existing.position, result.position)
            grouped[key] = existing
        }

        response.results = Array(grouped.values)
    }

    private func canonicalKey(for result: SearchResult) -> String {
        if let url = result.url,
           var components = URLComponents(url: SearchURLIdentity.removingTrackers(from: url), resolvingAgainstBaseURL: false) {
            components.fragment = nil
            components.host = components.host?.lowercased()
            return components.string ?? url.absoluteString
        }

        return result.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct SimpleScorePlugin: SearchPlugin {
    let id = "simple-score"
    let name = "Result reranker"

    func process(request: SearchRequest, response: inout SearchResponse) {
        response.results = response.results.map { result in
            var result = result
            let engineBonus = Double(result.engineIDs.count) * 2.5
            let positionBonus = max(0, 15 - Double(result.position))
            let categoryBonus = result.category == request.preferences.category ? 3.0 : 0.0
            result.score = engineBonus + positionBonus + categoryBonus + freshnessBonus(result.publishedAt)
            return result
        }
        .sorted { lhs, rhs in
            if lhs.score == rhs.score {
                return lhs.position < rhs.position
            }
            return lhs.score > rhs.score
        }

        var seenSuggestions: Set<String> = []
        response.suggestions = response.suggestions.filter { suggestion in
            let key = suggestion.value.lowercased()
            guard !seenSuggestions.contains(key) else { return false }
            seenSuggestions.insert(key)
            return true
        }

        var seenAnswers: Set<String> = []
        response.answers = response.answers.filter { answer in
            let key = "\(answer.title.lowercased())|\(answer.body.lowercased())"
            guard !seenAnswers.contains(key) else { return false }
            seenAnswers.insert(key)
            return true
        }
    }

    /// Dated results get a recency boost so fresh coverage outranks stale
    /// pages when engines supply publication dates.
    private func freshnessBonus(_ publishedAt: Date?) -> Double {
        guard let publishedAt else { return 0 }
        let age = Date().timeIntervalSince(publishedAt)
        switch age {
        case ..<86_400: return 6
        case ..<(7 * 86_400): return 4
        case ..<(30 * 86_400): return 2
        default: return 0
        }
    }
}

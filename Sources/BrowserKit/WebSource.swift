// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

// MARK: - Web sources

/// One source the web-search loop pulled in for a message: a search result the
/// model saw or a page it fetched. `number` is the turn-global citation number
/// used for inline `[n]` markers, so it is stable between the tool transcript,
/// the streamed answer, and the Sources sheet.
public struct WebSource: Codable, Hashable, Identifiable, Sendable {
    public var number: Int
    public var title: String
    public var urlString: String

    public init(number: Int, title: String, urlString: String) {
        self.number = number
        self.title = title
        self.urlString = urlString
    }

    public var id: Int { number }
    public var url: URL? { URL(string: urlString) }
    /// Hostname without a `www.` prefix, for favicons and captions.
    public var domain: String {
        guard let host = url?.host else { return urlString }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    public static func encodeList(_ sources: [WebSource]) -> String? {
        guard !sources.isEmpty,
              let data = try? JSONEncoder().encode(sources) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func decodeList(_ json: String?) -> [WebSource] {
        guard let json, let data = json.data(using: .utf8),
              let sources = try? JSONDecoder().decode([WebSource].self, from: data) else { return [] }
        return sources
    }
}

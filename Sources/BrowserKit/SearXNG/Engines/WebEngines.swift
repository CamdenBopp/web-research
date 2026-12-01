// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  WebEngines.swift
//  Enchanted
//
//  Engines that return real organic web content (as opposed to the generated
//  search-link engines): DuckDuckGo's HTML endpoint for general web results,
//  Google News RSS for dated headlines, and the arXiv Atom API for papers.
//  Endpoint shapes were validated live before parsing rules were written.
//

import Foundation

// MARK: - DuckDuckGo Web (organic results)

/// Scrapes `html.duckduckgo.com/html` — the no-JS endpoint DuckDuckGo serves
/// to text browsers. This is the only keyless source of general organic web
/// results, so it anchors the `general` category. Supports `df` recency.
struct DuckDuckGoWebEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "duckduckgo-web",
        name: "DuckDuckGo Web",
        shortcut: "ddgw",
        categories: [.general, .news, .academic],
        paging: false,
        timeRangeSupport: true,
        summary: "Organic web results from DuckDuckGo's HTML endpoint.",
        officialAPI: nil
    )

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var components = URLComponents(string: "https://html.duckduckgo.com/html/")!
        var queryItems = [URLQueryItem(name: "q", value: request.query)]
        // News searches without an explicit range still want recent pages.
        let timeRange = request.preferences.timeRange
            ?? (request.preferences.category == .news ? .week : nil)
        if let timeRange {
            queryItems.append(URLQueryItem(name: "df", value: timeRange.ddgParameter))
        }
        components.queryItems = queryItems

        let html = try await textRequest(url: components.url!, session: session)
        return response(html: html, request: request)
    }

    func response(html: String, request: SearchRequest) -> EngineSearchResponse {
        let results = parseResults(html: html, request: request)
        guard !results.isEmpty else {
            let message: String
            if html.contains("No results found for") {
                message = "no matching results for this query and time filter"
            } else if html.contains("anomaly.js") || html.contains("anomaly-modal") {
                message = "blocked by a bot challenge; no search results retrieved"
            } else {
                message = "no results parsed; response may be blocked or its format may have changed"
            }
            return EngineSearchResponse(diagnostics: ["\(descriptor.name): \(message)"])
        }
        return EngineSearchResponse(results: results)
    }

    private func parseResults(html: String, request: SearchRequest) -> [SearchResult] {
        // Each organic result lives in a `<div class="result results_links …">`
        // block; ads carry `result--ad` in the same class list.
        let blocks = html.components(separatedBy: "class=\"result results_links")
            .dropFirst()
            .prefix(request.preferences.resultsPerEngine + 4)

        var results: [SearchResult] = []
        for block in blocks {
            guard results.count < request.preferences.resultsPerEngine else { break }
            // The class list continues at the start of the chunk — ads carry
            // `result--ad` there.
            guard !block.prefix(160).contains("result--ad") else { continue }

            guard let anchor = block.firstRegexMatch(pattern: "<a([^>]*class=\"result__a\"[^>]*)>(.*?)</a>"),
                  let href = anchor[0].firstRegexMatch(pattern: "href=\"([^\"]*)\"")?.first,
                  let url = resolveResultURL(href),
                  !url.absoluteString.contains("duckduckgo.com/y.js")
            else { continue }

            let title = decodeHTMLEntities(stripTags(anchor[1]))
            guard !title.isEmpty else { continue }

            let snippet = block.firstRegexMatch(pattern: "<a[^>]*class=\"result__snippet\"[^>]*>(.*?)</a>")
                .map { decodeHTMLEntities(stripTags($0[0])) } ?? ""

            results.append(
                SearchResult(
                    title: title,
                    url: url,
                    snippet: snippet,
                    category: request.preferences.category,
                    engineIDs: [descriptor.id],
                    engineNames: [descriptor.name],
                    position: results.count + 1,
                    score: 0,
                    thumbnailURL: nil,
                    metadata: "DuckDuckGo"
                )
            )
        }

        return results
    }

    /// DuckDuckGo serves either direct hrefs or `//duckduckgo.com/l/?uddg=…`
    /// redirect wrappers depending on the response variant; unwrap the latter.
    private func resolveResultURL(_ href: String) -> URL? {
        var absolute = href
        if absolute.hasPrefix("//") {
            absolute = "https:" + absolute
        } else if absolute.hasPrefix("/") {
            absolute = "https://duckduckgo.com" + absolute
        }
        guard let url = URL(string: absolute) else { return nil }

        if url.host?.hasSuffix("duckduckgo.com") == true,
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let target = components.queryItems?.first(where: { $0.name == "uddg" })?.value,
           let unwrapped = URL(string: target) {
            return unwrapped
        }

        return url
    }
}

// MARK: - Google News (RSS)

/// Google News RSS gives broad, dated headline coverage with publisher
/// attribution. Its article links resolve to a JS interstitial rather than
/// the article itself, so results are flagged `isIndexOnlyLink` — consumers
/// should surface the headline/date/publisher and find the article via a
/// general web search rather than fetching the link.
struct GoogleNewsEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "google-news",
        name: "Google News",
        shortcut: "gn",
        categories: [.news],
        paging: false,
        timeRangeSupport: true,
        summary: "Dated news headlines with publisher attribution via Google News RSS.",
        officialAPI: nil
    )

    private static let pubDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        var query = request.query
        if let timeRange = request.preferences.timeRange {
            query += " when:\(timeRange.googleNewsWhen)"
        }

        var components = URLComponents(string: "https://news.google.com/rss/search")!
        components.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "hl", value: "en-US"),
            URLQueryItem(name: "gl", value: "US"),
            URLQueryItem(name: "ceid", value: "US:en")
        ]

        let xml = try await textRequest(url: components.url!, session: session, accept: "application/rss+xml,application/xml,text/xml")
        let items = MiniFeedParser().parse(data: Data(xml.utf8))

        let results: [SearchResult] = items.prefix(request.preferences.resultsPerEngine).enumerated().compactMap { offset, item in
            guard let url = URL(string: item.link), !item.title.isEmpty else { return nil }

            // Headlines arrive as "Title - Publisher"; drop the suffix when it
            // duplicates the <source> element.
            var title = item.title
            if !item.sourceName.isEmpty, title.hasSuffix(" - \(item.sourceName)") {
                title = String(title.dropLast(item.sourceName.count + 3))
            }

            return SearchResult(
                title: title,
                url: url,
                snippet: "",
                category: .news,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: nil,
                metadata: item.sourceName.isEmpty ? "Google News" : item.sourceName,
                publishedAt: Self.pubDateFormatter.date(from: item.date),
                publisherDomain: URL(string: item.sourceURL)?.host.map(stripWWW),
                isIndexOnlyLink: true
            )
        }

        return EngineSearchResponse(results: results)
    }
}

// MARK: - arXiv (Atom API)

/// arXiv's export API — keyless Atom feed over paper metadata. Registered
/// under the `academic` category so it only runs for scholarly queries.
struct ArXivEngine: SearchEngine {
    let descriptor = SearchEngineDescriptor(
        id: "arxiv",
        name: "arXiv",
        shortcut: "ax",
        categories: [.academic],
        paging: false,
        timeRangeSupport: false,
        summary: "Academic paper search via the arXiv Atom API.",
        officialAPI: URL(string: "https://info.arxiv.org/help/api/")
    )

    // ISO8601DateFormatter is thread-safe and never mutated after creation.
    nonisolated(unsafe) private static let publishedFormatter = ISO8601DateFormatter()

    func search(request: SearchRequest, session: URLSession) async throws -> EngineSearchResponse {
        let sanitized = request.query.replacingOccurrences(of: "\"", with: "")
        var components = URLComponents(string: "https://export.arxiv.org/api/query")!
        components.queryItems = [
            URLQueryItem(name: "search_query", value: "all:\"\(sanitized)\""),
            URLQueryItem(name: "max_results", value: String(request.preferences.resultsPerEngine)),
            URLQueryItem(name: "sortBy", value: "relevance")
        ]

        let xml = try await textRequest(url: components.url!, session: session, accept: "application/atom+xml,application/xml,text/xml")
        let items = MiniFeedParser().parse(data: Data(xml.utf8))

        let results: [SearchResult] = items.enumerated().compactMap { offset, item in
            // Entry `id` is the canonical abs URL (http://arxiv.org/abs/…).
            let absLink = item.id.replacingOccurrences(of: "http://", with: "https://")
            guard let url = URL(string: absLink), url.path.contains("/abs/"), !item.title.isEmpty else { return nil }

            var snippetParts: [String] = []
            if !item.authors.isEmpty {
                snippetParts.append(item.authors.prefix(3).joined(separator: ", "))
            }
            if !item.summary.isEmpty {
                snippetParts.append(String(item.summary.prefix(280)))
            }

            return SearchResult(
                title: item.title,
                url: url,
                snippet: snippetParts.joined(separator: " — "),
                category: .academic,
                engineIDs: [descriptor.id],
                engineNames: [descriptor.name],
                position: offset + 1,
                score: 0,
                thumbnailURL: nil,
                metadata: "arXiv",
                publishedAt: Self.publishedFormatter.date(from: item.date)
            )
        }

        return EngineSearchResponse(results: results)
    }
}

// MARK: - Minimal RSS/Atom parser

/// Collects the handful of fields the engines above need from RSS `<item>`
/// or Atom `<entry>` elements. Used synchronously within a single engine
/// call, so it never crosses concurrency domains.
final class MiniFeedParser: NSObject, XMLParserDelegate {
    struct Item {
        var title = ""
        var link = ""
        var id = ""
        var date = ""
        var summary = ""
        var sourceName = ""
        var sourceURL = ""
        var authors: [String] = []
    }

    private var items: [Item] = []
    private var current: Item?
    private var text = ""
    private var insideAuthor = false

    func parse(data: Data) -> [Item] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return items
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "item", "entry":
            current = Item()
        case "author":
            insideAuthor = true
        case "link":
            // Atom links carry the target in `href`; prefer rel="alternate".
            if current != nil, let href = attributeDict["href"] {
                let rel = attributeDict["rel"] ?? "alternate"
                if rel == "alternate" || current?.link.isEmpty == true {
                    current?.link = href
                }
            }
        case "source":
            current?.sourceURL = attributeDict["url"] ?? ""
        default:
            break
        }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text += String(decoding: CDATABlock, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard current != nil else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)

        switch elementName {
        case "item", "entry":
            if var item = current {
                if item.link.isEmpty { item.link = item.id }
                items.append(item)
            }
            current = nil
        case "title":
            current?.title = collapseWhitespace(value)
        case "link":
            if !value.isEmpty { current?.link = value }
        case "id", "guid":
            if current?.id.isEmpty == true { current?.id = value }
        case "pubDate", "published", "updated":
            if current?.date.isEmpty == true { current?.date = value }
        case "description", "summary", "content":
            current?.summary = collapseWhitespace(stripTags(decodeHTMLEntities(value)))
        case "name" where insideAuthor:
            current?.authors.append(value)
        case "author":
            insideAuthor = false
        case "source":
            current?.sourceName = value
        default:
            break
        }
        text = ""
    }
}

// MARK: - Shared HTML/text helpers

private func stripTags(_ html: String) -> String {
    html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func collapseWhitespace(_ text: String) -> String {
    text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

private func stripWWW(_ host: String) -> String {
    host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
}

/// Decodes the named entities that actually appear in search markup plus all
/// numeric (`&#123;` / `&#x1F600;`) forms.
private func decodeHTMLEntities(_ text: String) -> String {
    guard text.contains("&") else { return text }

    var result = text

    while let match = result.firstRegexMatch(pattern: "&#(x?)([0-9a-fA-F]+);", includeFullMatch: true) {
        let scalarValue = match[1].lowercased() == "x"
            ? UInt32(match[2], radix: 16)
            : UInt32(match[2])
        let replacement = scalarValue.flatMap(Unicode.Scalar.init).map(String.init) ?? ""
        result = result.replacingOccurrences(of: match[0], with: replacement)
    }

    // `&amp;` must decode last so "&amp;lt;" doesn't double-decode to "<".
    let named: [(String, String)] = [
        ("&quot;", "\""), ("&apos;", "'"),
        ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " "), ("&ndash;", "–"),
        ("&mdash;", "—"), ("&hellip;", "…"), ("&rsquo;", "'"), ("&lsquo;", "'"),
        ("&rdquo;", "\u{201D}"), ("&ldquo;", "\u{201C}"), ("&amp;", "&")
    ]
    for (entity, replacement) in named {
        result = result.replacingOccurrences(of: entity, with: replacement)
    }

    return result
}

extension String {
    /// First regex match's capture groups (dot matches newlines). With
    /// `includeFullMatch`, index 0 is the whole match and groups follow.
    func firstRegexMatch(pattern: String, includeFullMatch: Bool = false) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return nil }
        let range = NSRange(startIndex..., in: self)
        guard let match = regex.firstMatch(in: self, range: range) else { return nil }

        let indices = includeFullMatch ? Array(0..<match.numberOfRanges) : Array(1..<match.numberOfRanges)
        return indices.map { index in
            guard let range = Range(match.range(at: index), in: self) else { return "" }
            return String(self[range])
        }
    }
}

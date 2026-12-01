// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// Derived from Defuddle; upstream MIT notice: LICENSES/Defuddle-MIT.txt
import Foundation
import SwiftSoup

private let defuddleEntryPointSelectors = [
    ".post-content",
    ".post-body",
    ".article-content",
    "#article-content",
    ".entry-content",
    ".article-wrapper",
    ".content-article",
    ".markdown-body",
    "article",
    "[role='article']",
    "main",
    "[role='main']",
    ".article-body",
    "#content",
    "body"
]

private let defuddleExactRemovalSelectors = [
    "script",
    "style",
    "noscript",
    "meta",
    "link",
    "nav",
    "footer",
    "form",
    "dialog",
    "canvas",
    "aside:not(.callout):not([data-callout])",
    "[role='dialog']",
    "[role='alertdialog']",
    ".navigation",
    ".menu",
    ".breadcrumbs",
    ".newsletter",
    ".related",
    ".recommended",
    ".share",
    ".social",
    ".sidebar",
    ".cookie",
    ".advertisement",
    ".ad",
    "#comments",
    ".comments",
    ".toc",
    ".pagination"
]

private let defuddlePartialRemovalTerms = [
    "advert",
    "banner",
    "breadcrumb",
    "comment",
    "cookie",
    "footer",
    "header",
    "menu",
    "nav",
    "newsletter",
    "pagination",
    "promo",
    "recommended",
    "related",
    "share",
    "sidebar",
    "social",
    "sponsor",
    "subscribe",
    "trending",
    "widget"
]

private let defuddleContentClassTerms = [
    "article",
    "body",
    "content",
    "entry",
    "main",
    "markdown",
    "post",
    "story"
]

protocol DefuddleSiteExtractor {
    var extractorType: String { get }
    func canExtract(document: Document, url: URL) throws -> Bool
    func extract(document: Document, url: URL, options: DefuddleOptions) throws -> DefuddleExtraction
}

final class Defuddle {
    private let url: URL
    private let options: DefuddleOptions

    init(url: URL, options: DefuddleOptions = DefuddleOptions()) {
        self.url = url
        self.options = options
    }

    static func parse(html: String, url: URL, options: DefuddleOptions = DefuddleOptions()) throws -> DefuddleResponse {
        try Defuddle(url: url, options: options).parse(html: html)
    }

    func parse(html: String) throws -> DefuddleResponse {
        let start = Date()
        let document = try SwiftSoup.parse(html, url.absoluteString)
        try normalizeDocument(document)

        let schemaOrgData = extractSchemaOrgData(document: document)
        let metaTags = try extractMetaTags(document: document)

        var metadata = try extractMetadata(document: document, schemaOrgData: schemaOrgData, metaTags: metaTags)
        var contentHTML = ""
        var extractorType: String?
        var variables: [String: String] = [:]
        var debugRemovals: [DefuddleDebugRemoval] = []

        if let extraction = try extractWithRegistry(document: document) {
            extractorType = extraction.extractorType
            contentHTML = extraction.contentHTML
            metadata.title = extraction.title ?? metadata.title
            metadata.author = extraction.author ?? metadata.author
            metadata.published = extraction.published ?? metadata.published
            metadata.site = extraction.site ?? metadata.site
            metadata.description = extraction.description ?? metadata.description
            metadata.image = extraction.image ?? metadata.image
            metadata.language = extraction.language ?? metadata.language
            variables = extraction.variables
        } else {
            let root = try findContentRoot(document: document)
            contentHTML = try cleanContentHTML(from: root, pageTitle: metadata.title, debugRemovals: &debugRemovals)
        }

        if options.standardize {
            contentHTML = try standardizeContentHTML(contentHTML, pageTitle: metadata.title)
        }

        let markdown = options.markdown || options.separateMarkdown
            ? try DefuddleMarkdownRenderer.render(html: contentHTML, baseURL: url)
            : nil

        let wordCount = countWords(markdown ?? stripHTML(contentHTML))
        let parseTime = Date().timeIntervalSince(start)

        return DefuddleResponse(
            title: metadata.title,
            description: metadata.description,
            domain: metadata.domain,
            favicon: metadata.favicon,
            image: metadata.image,
            language: metadata.language,
            parseTime: parseTime,
            published: metadata.published,
            author: metadata.author,
            site: metadata.site,
            schemaOrgData: schemaOrgData,
            wordCount: wordCount,
            content: options.markdown && !options.separateMarkdown ? (markdown ?? contentHTML) : contentHTML,
            contentMarkdown: options.separateMarkdown ? markdown : nil,
            extractorType: extractorType,
            metaTags: metaTags,
            debug: options.debug ? DefuddleDebugInfo(contentSelector: metadata.site, removals: debugRemovals) : nil,
            profile: nil,
            variables: variables.isEmpty ? nil : variables
        )
    }

    /// True when one of the dedicated site extractors (GitHub issues/PRs,
    /// Reddit, Mastodon statuses) claims this page — used by the pipeline to
    /// prefer Defuddle over the generic FiveFilters chain for those pages.
    /// URL pre-gates keep the common case free of an extra parse.
    static func hasDedicatedExtractor(html: String, url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        let maybeGitHub = host.contains("github.com") && (path.contains("/issues/") || path.contains("/pull/"))
        let maybeReddit = host.contains("reddit.com")
        let maybeMastodon = url.absoluteString.range(of: #"/@[^/]+/\d+"#, options: .regularExpression) != nil
        guard maybeGitHub || maybeReddit || maybeMastodon else { return false }
        guard let document = try? SwiftSoup.parse(html, url.absoluteString) else { return false }
        let extractors: [DefuddleSiteExtractor] = [
            DefuddleGitHubExtractor(),
            DefuddleRedditExtractor(),
            DefuddleMastodonExtractor()
        ]
        return extractors.contains { (try? $0.canExtract(document: document, url: url)) == true }
    }

    private func extractWithRegistry(document: Document) throws -> DefuddleExtraction? {
        let extractors: [DefuddleSiteExtractor] = [
            DefuddleGitHubExtractor(),
            DefuddleRedditExtractor(),
            DefuddleMastodonExtractor()
        ]

        for extractor in extractors {
            if try extractor.canExtract(document: document, url: url) {
                return try extractor.extract(document: document, url: url, options: options)
            }
        }

        return nil
    }

    private func normalizeDocument(_ document: Document) throws {
        // Promote lazy image URLs before we clean the DOM.
        for image in try document.select("img[data-src], img[data-lazy-src], img[data-original], img[data-srcset]").array() {
            if try image.attr("src").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let candidate = try image.attr("data-src").nonEmpty
                    ?? image.attr("data-lazy-src").nonEmpty
                    ?? image.attr("data-original").nonEmpty
                if let candidate {
                    try image.attr("src", candidate)
                }
            }
        }
    }

    private func extractMetaTags(document: Document) throws -> [DefuddleMetaTagItem] {
        try document.select("meta").array().compactMap { meta in
            let content = try meta.attr("content").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { return nil }
            return DefuddleMetaTagItem(
                name: try meta.attr("name").nonEmpty,
                property: try meta.attr("property").nonEmpty,
                content: content
            )
        }
    }

    private func extractSchemaOrgData(document: Document) -> [[String: Any]] {
        let scripts = ScriptElements.withType("application/ld+json", in: document)
        return scripts.compactMap { script in
            let data = Data(((try? script.html()) ?? "").utf8)
            guard let json = try? JSONSerialization.jsonObject(with: data) else {
                return nil
            }

            if let array = json as? [[String: Any]] {
                return ["@graph": array]
            }
            return json as? [String: Any]
        }
    }

    private func extractMetadata(
        document: Document,
        schemaOrgData: [[String: Any]],
        metaTags: [DefuddleMetaTagItem]
    ) throws -> DefuddleMetadata {
        let title = firstNonEmpty([
            metaContent(metaTags, property: "og:title"),
            metaContent(metaTags, property: "twitter:title"),
            metaContent(metaTags, name: "title"),
            try document.title().nonEmpty,
            try document.select("h1").first()?.text().nonEmpty
        ]) ?? "Untitled"

        let description = firstNonEmpty([
            metaContent(metaTags, name: "description"),
            metaContent(metaTags, property: "og:description"),
            schemaValue(schemaOrgData, keys: ["description"]),
            try document.select("article p, main p, p").first()?.text().nonEmpty
        ]) ?? ""

        let author = firstNonEmpty([
            metaContent(metaTags, name: "author"),
            metaContent(metaTags, property: "article:author"),
            schemaValue(schemaOrgData, keys: ["author.name", "creator.name"]),
            try authorFromDocument(document)
        ]) ?? ""

        let site = firstNonEmpty([
            metaContent(metaTags, property: "og:site_name"),
            schemaValue(schemaOrgData, keys: ["publisher.name", "isPartOf.name"]),
            url.host?.replacingOccurrences(of: "www.", with: "")
        ]) ?? ""

        let image = firstNonEmpty([
            metaContent(metaTags, property: "og:image"),
            metaContent(metaTags, property: "twitter:image"),
            schemaValue(schemaOrgData, keys: ["image.url", "image"]),
            try document.select("article img, main img, img").first()?.attr("src").nonEmpty
        ]) ?? ""

        let favicon = firstNonEmpty([
            try document.select("link[rel~='icon']").first()?.attr("href").nonEmpty,
            url.scheme.flatMap { "\(String($0))://\(url.host ?? "")/favicon.ico" }
        ]) ?? ""

        let language = firstNonEmpty([
            try document.select("html").first()?.attr("lang").nonEmpty,
            metaContent(metaTags, property: "og:locale"),
            schemaValue(schemaOrgData, keys: ["inLanguage"])
        ]) ?? ""

        let published = firstNonEmpty([
            metaContent(metaTags, property: "article:published_time"),
            metaContent(metaTags, name: "pubdate"),
            schemaValue(schemaOrgData, keys: ["datePublished", "dateCreated"]),
            try document.select("time[datetime]").first()?.attr("datetime").nonEmpty
        ]) ?? ""

        return DefuddleMetadata(
            title: cleanTitle(title, site: site),
            description: description,
            domain: url.host?.replacingOccurrences(of: "www.", with: "") ?? "",
            favicon: resolveURLString(favicon, relativeTo: url),
            image: resolveURLString(image, relativeTo: url),
            language: language,
            published: published,
            author: author,
            site: site
        )
    }

    private func authorFromDocument(_ document: Document) throws -> String? {
        for selector in ["[rel='author']", ".author", "[itemprop='author']", "a[href*='/author/']"] {
            if let element = try document.select(selector).first() {
                let text = try element.text().trimmingCharacters(in: .whitespacesAndNewlines)
                if text.count > 1 && text.count < 100 {
                    return text
                }
            }
        }
        return nil
    }

    private func metaContent(_ tags: [DefuddleMetaTagItem], name: String? = nil, property: String? = nil) -> String? {
        tags.first {
            (name != nil && $0.name?.caseInsensitiveCompare(name!) == .orderedSame)
                || (property != nil && $0.property?.caseInsensitiveCompare(property!) == .orderedSame)
        }?.content.nonEmpty
    }

    private func schemaValue(_ data: [[String: Any]], keys: [String]) -> String? {
        for key in keys {
            for object in data {
                if let value = schemaLookup(object, keyPath: key) {
                    return value
                }
                if let graph = object["@graph"] as? [[String: Any]] {
                    for item in graph {
                        if let value = schemaLookup(item, keyPath: key) {
                            return value
                        }
                    }
                }
            }
        }
        return nil
    }

    private func schemaLookup(_ object: [String: Any], keyPath: String) -> String? {
        let segments = keyPath.split(separator: ".").map(String.init)
        var current: Any? = object
        for segment in segments {
            if segment == "[]" {
                if let array = current as? [[String: Any]] {
                    current = array.first
                } else {
                    return nil
                }
            } else if let dict = current as? [String: Any] {
                current = dict[segment]
            } else {
                return nil
            }
        }

        if let string = current as? String {
            return string.nonEmpty
        }
        if let dict = current as? [String: Any], let url = dict["url"] as? String {
            return url.nonEmpty
        }
        return nil
    }

    func findContentRoot(document: Document) throws -> Element {
        if let selector = options.contentSelector,
           let forced = try document.select(selector).first() {
            return forced
        }

        var candidates: [Element] = []
        for selector in defuddleEntryPointSelectors {
            candidates.append(contentsOf: try document.select(selector).array())
        }
        if candidates.isEmpty, let body = document.body() {
            candidates = [body]
        }

        let index = DefuddleScoreIndex(root: document)
        var best: (element: Element, score: Double)?
        for candidate in candidates {
            let blocks = try candidate.select("article, main, section, div, td").array()
            let pool = [candidate] + blocks
            for element in pool {
                let score = try scoreElement(element, index: index)
                if best == nil || score > best!.score {
                    best = (element, score)
                }
            }
        }

        return best?.element ?? (document.body() ?? document)
    }

    /// Pass `index` when the tree will not change during scoring; without it
    /// every input is measured by walking the element's subtree.
    private func scoreElement(_ element: Element, index: DefuddleScoreIndex? = nil) throws -> Double {
        if let stats = index?.stats(for: element) {
            return try score(element, stats)
        }
        let text = try element.text()
        let wordCount = countWords(text)
        if wordCount == 0 { return 0 }
        return try score(element, DefuddleScoreIndex.Stats(
            words: wordCount,
            commas: text.filter { $0 == "," }.count,
            paragraphs: try element.select("p").count,
            links: try element.select("a").count,
            images: try element.select("img").count,
            hasRichContent: try element.select("pre, code, blockquote, figure, img, table").count > 0,
            hasChrome: try element.select("nav, aside, footer").count > 0
        ))
    }

    private func score(_ element: Element, _ stats: DefuddleScoreIndex.Stats) throws -> Double {
        if stats.words == 0 { return 0 }
        let linkDensity = Double(max(0, stats.links)) / Double(max(1, stats.words))

        var score = Double(stats.words)
        score += Double(stats.paragraphs * 10)
        score += Double(stats.commas)
        score -= linkDensity * 120
        score -= Double(stats.images) * 1.5

        let classString = try element.className() + " " + element.id()
        let lowered = classString.lowercased()
        if defuddleContentClassTerms.contains(where: lowered.contains) {
            score += 25
        }
        if defuddlePartialRemovalTerms.contains(where: lowered.contains) {
            score -= 30
        }
        if stats.hasRichContent {
            score += 15
        }
        if stats.hasChrome {
            score -= 25
        }

        return score
    }

    private func cleanContentHTML(
        from root: Element,
        pageTitle: String,
        debugRemovals: inout [DefuddleDebugRemoval]
    ) throws -> String {
        try removeByExactSelectors(root: root, debugRemovals: &debugRemovals)
        if options.removePartialSelectors {
            try removeByPartialHeuristics(root: root, debugRemovals: &debugRemovals)
        }
        if options.removeHiddenElements {
            try removeHiddenElements(root: root, debugRemovals: &debugRemovals)
        }
        if options.removeLowScoring {
            try pruneLowScoringDescendants(root: root, debugRemovals: &debugRemovals)
        }
        if options.removeSmallImages {
            try removeSmallImages(root: root, debugRemovals: &debugRemovals)
        }
        if options.removeImages {
            try root.select("img, picture, figure").remove()
        }
        try normalizeRoot(root, pageTitle: pageTitle)
        return try root.html()
    }

    private func removeByExactSelectors(root: Element, debugRemovals: inout [DefuddleDebugRemoval]) throws {
        guard options.removeExactSelectors else { return }
        for selector in defuddleExactRemovalSelectors {
            for element in try root.select(selector).array() {
                if options.debug {
                    debugRemovals.append(.init(step: "removeExactSelectors", selector: selector, reason: "exact selector match", text: try previewText(for: element)))
                }
                try element.remove()
            }
        }
    }

    private func removeByPartialHeuristics(root: Element, debugRemovals: inout [DefuddleDebugRemoval]) throws {
        for element in try root.getAllElements().array() {
            let tag = element.tagName().lowercased()
            if ["code", "pre", "article", "main", "body"].contains(tag) { continue }

            let attrs = [
                try element.className(),
                element.id(),
                (try? element.attr("data-testid")) ?? "",
                (try? element.attr("data-test")) ?? "",
                (try? element.attr("aria-label")) ?? ""
            ]
            .joined(separator: " ")
            .lowercased()

            guard !attrs.isEmpty, defuddlePartialRemovalTerms.contains(where: attrs.contains) else { continue }
            if try isLikelyContent(element) { continue }

            if options.debug {
                debugRemovals.append(.init(step: "removePartialSelectors", selector: nil, reason: "partial match", text: try previewText(for: element)))
            }
            try element.remove()
        }
    }

    private func removeHiddenElements(root: Element, debugRemovals: inout [DefuddleDebugRemoval]) throws {
        for element in try root.getAllElements().array() {
            let className = try element.className().lowercased()
            let style = ((try? element.attr("style")) ?? "").lowercased()
            let hidden = element.hasAttr("hidden")
            let ariaHidden = ((try? element.attr("aria-hidden")) ?? "").lowercased() == "true"
            let isHidden = hidden || ariaHidden || className.contains(" hidden") || className == "hidden" || className.contains("sr-only") || style.contains("display:none") || style.contains("visibility:hidden")
            if isHidden {
                if options.debug {
                    debugRemovals.append(.init(step: "removeHiddenElements", selector: nil, reason: "hidden element", text: try previewText(for: element)))
                }
                try element.remove()
            }
        }
    }

    private func pruneLowScoringDescendants(root: Element, debugRemovals: inout [DefuddleDebugRemoval]) throws {
        for element in try root.select("section, div, aside, nav, ul").array().reversed() {
            let tag = element.tagName().lowercased()
            if ["article", "main"].contains(tag) { continue }
            let score = try scoreElement(element)
            let words = countWords(try element.text())
            if words < 12 || score < 15 {
                if try isLikelyContent(element) { continue }
                if options.debug {
                    debugRemovals.append(.init(step: "pruneLowScoring", selector: nil, reason: "score \(String(format: "%.1f", score))", text: try previewText(for: element)))
                }
                try element.remove()
            }
        }
    }

    private func removeSmallImages(root: Element, debugRemovals: inout [DefuddleDebugRemoval]) throws {
        for image in try root.select("img").array() {
            let width = Int(try image.attr("width")) ?? 0
            let height = Int(try image.attr("height")) ?? 0
            let src = try image.attr("src").lowercased()
            let likelyTiny = (width > 0 && width < 64) || (height > 0 && height < 64) || src.contains("sprite") || src.contains("icon") || src.contains("emoji")
            if likelyTiny {
                if options.debug {
                    debugRemovals.append(.init(step: "removeSmallImages", selector: nil, reason: "small image", text: src))
                }
                try image.remove()
            }
        }
    }

    private func normalizeRoot(_ root: Element, pageTitle: String) throws {
        if let firstHeading = try root.select("h1, h2").first() {
            let headingText = try firstHeading.text().trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedComparableText(headingText) == normalizedComparableText(pageTitle) {
                try firstHeading.remove()
            }
        }

        for heading in try root.select("h1").array() {
            try heading.tagName("h2")
        }
    }

    private func standardizeContentHTML(_ html: String, pageTitle: String) throws -> String {
        let document = try SwiftSoup.parseBodyFragment(html, url.absoluteString)
        guard let body = document.body() else { return html }

        for heading in try body.select("h1").array() {
            try heading.tagName("h2")
        }

        for heading in try body.select("h1, h2, h3, h4, h5, h6").array() {
            if let anchor = try heading.select("a").first(),
               normalizedComparableText(try heading.text()) == normalizedComparableText(try anchor.text()) {
                try heading.html(htmlEscape(try anchor.text()))
            }
        }

        if let firstHeading = try body.select("h1, h2").first(),
           normalizedComparableText(try firstHeading.text()) == normalizedComparableText(pageTitle) {
            try firstHeading.remove()
        }

        for callout in try body.select("div.markdown-alert, div.callout[data-callout], aside[class*='callout'], div.alert").array() {
            let type = inferCalloutType(callout)
            let title = firstNonEmpty([
                try? callout.select(".markdown-alert-title, .callout-title-inner, .callout-title").first()?.text(),
                type.capitalized
            ]) ?? "Note"
            let content = try callout.text().trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = """
            <blockquote data-callout="\(htmlEscape(type))">
            <p><strong>\(htmlEscape(title))</strong></p>
            <p>\(htmlEscape(content))</p>
            </blockquote>
            """
            try callout.after(replacement)
            try callout.remove()
        }

        return try body.html()
    }

    private func inferCalloutType(_ element: Element) -> String {
        let classes = (((try? element.className()) ?? "") + " " + ((try? element.attr("data-callout")) ?? "")).lowercased()
        if classes.contains("warning") { return "warning" }
        if classes.contains("danger") || classes.contains("error") { return "danger" }
        if classes.contains("tip") || classes.contains("success") { return "tip" }
        if classes.contains("important") { return "important" }
        return "info"
    }

    private func isLikelyContent(_ element: Element) throws -> Bool {
        let text = try element.text()
        let words = countWords(text)
        if words > 80 { return true }
        if try element.select("p, pre, code, blockquote, figure, img, table").count > 0 && words > 20 {
            return true
        }
        let classString = (try element.className() + " " + element.id()).lowercased()
        return defuddleContentClassTerms.contains(where: classString.contains)
    }

    private func previewText(for element: Element) throws -> String {
        let text = try element.text().trimmingCharacters(in: .whitespacesAndNewlines)
        return String(text.prefix(120))
    }

    private func cleanTitle(_ title: String, site: String) -> String {
        let separators = [" | ", " - ", " — ", " · "]
        for separator in separators {
            if title.contains(separator) {
                let parts = title.split(separator: Character(separator.trimmingCharacters(in: .whitespaces)))
                let strings = parts.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if strings.count >= 2, strings.last?.caseInsensitiveCompare(site) == .orderedSame {
                    return strings.dropLast().joined(separator: separator)
                }
            }
        }
        return title
    }

    private func normalizedComparableText(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "", options: .regularExpression)
    }

    private func firstNonEmpty(_ values: [String?]) -> String? {
        values.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    private func resolveURLString(_ value: String, relativeTo base: URL) -> String {
        if let absolute = URL(string: value), absolute.scheme != nil {
            return absolute.absoluteString
        }
        return URL(string: value, relativeTo: base)?.absoluteURL.absoluteString ?? value
    }

    private func countWords(_ text: String) -> Int {
        text.split { $0.isWhitespace || $0.isNewline }.count
    }

    private func stripHTML(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func htmlEscape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

private struct DefuddleMetadata {
    var title: String
    var description: String
    var domain: String
    var favicon: String
    var image: String
    var language: String
    var published: String
    var author: String
    var site: String
}

private struct DefuddleComment {
    var author: String
    var date: String
    var contentHTML: String
    var depth: Int
    var score: String?
    var url: String?
}

private func buildDefuddleCommentHTML(_ comments: [DefuddleComment], sectionTitle: String = "Replies") -> String {
    guard !comments.isEmpty else { return "" }

    var html = "<section data-defuddle=\"comments\"><h2>\(sectionTitle)</h2>"
    var currentDepth = 0

    for comment in comments {
        while currentDepth < comment.depth {
            html += "<ol>"
            currentDepth += 1
        }
        while currentDepth > comment.depth {
            html += "</ol>"
            currentDepth -= 1
        }

        let author = htmlEscaped(comment.author)
        let date = htmlEscaped(comment.date)
        let score = comment.score.map(htmlEscaped)
        let permalink = comment.url.map(htmlEscaped)

        html += "<li>"
        html += "<p><strong>\(author)</strong>"
        if !date.isEmpty {
            html += " <time>\(date)</time>"
        }
        if let score, !score.isEmpty {
            html += " <span>\(score)</span>"
        }
        if let permalink, !permalink.isEmpty {
            html += " <a href=\"\(permalink)\">link</a>"
        }
        html += "</p>"
        html += comment.contentHTML
        html += "</li>"
    }

    while currentDepth > 0 {
        html += "</ol>"
        currentDepth -= 1
    }

    html += "</section>"
    return html
}

private func buildDefuddleContentHTML(kind: String, bodyHTML: String, commentsHTML: String) -> String {
    var html = "<article data-defuddle=\"\(htmlEscaped(kind))\">"
    if !bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        html += "<section class=\"defuddle-content\">\(bodyHTML)</section>"
    }
    if !commentsHTML.isEmpty {
        html += commentsHTML
    }
    html += "</article>"
    return html
}

private func htmlEscaped(_ string: String) -> String {
    string
        .replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

private struct DefuddleGitHubExtractor: DefuddleSiteExtractor {
    let extractorType = "github"

    func canExtract(document: Document, url: URL) throws -> Bool {
        guard url.host?.contains("github.com") == true else { return false }
        let path = url.path
        guard path.contains("/issues/") || path.contains("/pull/") else { return false }
        return try document.select("main, .js-issue-title, [data-testid='issue-title'], .markdown-body").first() != nil
    }

    func extract(document: Document, url: URL, options: DefuddleOptions) throws -> DefuddleExtraction {
        let fallbackTitle = try document.title()
        let title = firstText(document, selectors: ["[data-testid='issue-title']", ".js-issue-title", ".gh-header-title"])
            ?? fallbackTitle
        let author = firstText(document, selectors: [
            "a[data-testid='issue-body-header-author']",
            ".IssueBodyHeaderAuthor-module__authorLoginLink--_S7aT",
            ".author"
        ]) ?? ""
        let published = firstAttr(document, selectors: ["relative-time[datetime]"], attr: "datetime") ?? ""

        let bodyHTML = try githubBodyHTML(document: document)
        let commentsHTML = options.includeReplies ? try githubCommentsHTML(document: document) : ""

        return DefuddleExtraction(
            extractorType: extractorType,
            contentHTML: buildDefuddleContentHTML(kind: "github", bodyHTML: bodyHTML, commentsHTML: commentsHTML),
            title: title,
            author: author,
            published: published,
            site: "GitHub",
            description: strippedPreview(bodyHTML),
            image: nil,
            language: nil,
            variables: [
                "title": title,
                "author": author,
                "site": "GitHub"
            ]
        )
    }

    private func githubBodyHTML(document: Document) throws -> String {
        if let body = try document.select("[data-testid='issue-body-viewer'] .markdown-body, .comment-body.markdown-body, .markdown-body").first() {
            return try cleanGitHubMarkdownBody(body)
        }
        return ""
    }

    private func githubCommentsHTML(document: Document) throws -> String {
        let commentNodes = try document.select("[data-wrapper-timeline-id] .react-issue-comment, .timeline-comment, .review-comment").array()
        var comments: [DefuddleComment] = []

        for node in commentNodes {
            guard let body = try node.select(".markdown-body").first() else { continue }
            let contentHTML = try cleanGitHubMarkdownBody(body)
            guard !contentHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let author = firstText(node, selectors: [
                ".ActivityHeader-module__AuthorLink--iofTU",
                "a[data-testid='avatar-link']",
                ".author"
            ]) ?? "Unknown"
            let date = firstAttr(node, selectors: ["relative-time[datetime]"], attr: "datetime") ?? ""
            comments.append(.init(author: author, date: isoDay(date), contentHTML: contentHTML, depth: 0, score: nil, url: nil))
        }

        return buildDefuddleCommentHTML(comments, sectionTitle: "Comments")
    }

    private func cleanGitHubMarkdownBody(_ element: Element) throws -> String {
        let fragment = try SwiftSoup.parseBodyFragment(element.outerHtml())
        guard let body = fragment.body(),
              let clone = body.children().first() else {
            return try element.html()
        }

        try clone.select("button, [data-testid*='button'], [data-testid*='menu'], .js-clipboard-copy, .zeroclipboard-container").remove()
        return try clone.html()
    }
}

private struct DefuddleRedditExtractor: DefuddleSiteExtractor {
    let extractorType = "reddit"

    func canExtract(document: Document, url: URL) throws -> Bool {
        guard url.host?.contains("reddit.com") == true else { return false }
        return try document.select("shreddit-post, .thing.link, h1").first() != nil
    }

    func extract(document: Document, url: URL, options: DefuddleOptions) throws -> DefuddleExtraction {
        if try document.select(".thing.link").first() != nil {
            return try extractOldReddit(document: document, url: url, options: options)
        }

        let title = firstText(document, selectors: ["h1"]) ?? "Reddit Post"
        let subreddit = regexCapture(url.absoluteString, pattern: #"/r/([^/]+)"#) ?? "reddit"
        let author = try document.select("shreddit-post").first()?.attr("author") ?? ""

        var bodyHTML = ""
        if let textBody = try document.select("shreddit-post [slot='text-body']").first() {
            bodyHTML += try textBody.html()
        }
        if let image = try document.select("shreddit-post #post-image img, shreddit-post img").first() {
            let src = try image.attr("src")
            if !src.isEmpty {
                bodyHTML += "<p><img src=\"\(htmlEscaped(src))\" alt=\"\" /></p>"
            }
        }

        let commentsHTML: String
        if options.includeReplies {
            let commentElements = try document.select("shreddit-comment").array()
            let comments = try commentElements.map { comment -> DefuddleComment in
                let author = try comment.attr("author")
                let date = isoDay(try comment.attr("created"))
                let score = try comment.attr("score").nonEmpty.map { "\($0) points" }
                let permalink = try comment.attr("permalink").nonEmpty.map { "https://reddit.com\($0)" }
                let depth = Int(try comment.attr("depth")) ?? 0
                let content = try comment.select("[slot='comment']").first()?.html() ?? ""
                return .init(author: author, date: date, contentHTML: content, depth: depth, score: score, url: permalink)
            }
            commentsHTML = buildDefuddleCommentHTML(comments, sectionTitle: "Comments")
        } else {
            commentsHTML = ""
        }

        return DefuddleExtraction(
            extractorType: extractorType,
            contentHTML: buildDefuddleContentHTML(kind: "reddit", bodyHTML: bodyHTML, commentsHTML: commentsHTML),
            title: title,
            author: author,
            published: nil,
            site: "r/\(subreddit)",
            description: strippedPreview(bodyHTML),
            image: nil,
            language: nil,
            variables: [
                "title": title,
                "author": author,
                "site": "r/\(subreddit)"
            ]
        )
    }

    private func extractOldReddit(document: Document, url: URL, options: DefuddleOptions) throws -> DefuddleExtraction {
        let thing = try document.select(".thing.link").first()
        let title = try thing?.select("a.title").first()?.text() ?? "Reddit Post"
        let author = try thing?.attr("data-author") ?? ""
        let subreddit = try thing?.attr("data-subreddit") ?? "reddit"
        let bodyHTML = try thing?.select(".usertext-body .md").first()?.html() ?? ""

        var comments: [DefuddleComment] = []
        if options.includeReplies,
           let commentArea = try document.select(".commentarea .sitetable").first() {
            comments = try collectOldRedditComments(container: commentArea, depth: 0)
        }

        return DefuddleExtraction(
            extractorType: extractorType,
            contentHTML: buildDefuddleContentHTML(kind: "reddit", bodyHTML: bodyHTML, commentsHTML: buildDefuddleCommentHTML(comments, sectionTitle: "Comments")),
            title: title,
            author: author,
            published: nil,
            site: "r/\(subreddit)",
            description: strippedPreview(bodyHTML),
            image: nil,
            language: nil,
            variables: [
                "title": title,
                "author": author,
                "site": "r/\(subreddit)"
            ]
        )
    }

    private func collectOldRedditComments(container: Element, depth: Int) throws -> [DefuddleComment] {
        var comments: [DefuddleComment] = []
        for comment in try container.select(":scope > .thing.comment").array() {
            let author = try comment.attr("data-author")
            let permalink = try comment.attr("data-permalink").nonEmpty.map { "https://reddit.com\($0)" }
            let score = try comment.select(".entry .tagline .score.unvoted").first()?.text().nonEmpty
            let date = isoDay(try comment.select("time[datetime]").first()?.attr("datetime") ?? "")
            let content = try comment.select(".entry .usertext-body .md").first()?.html() ?? ""
            comments.append(.init(author: author, date: date, contentHTML: content, depth: depth, score: score, url: permalink))

            if let child = try comment.select(".child > .sitetable").first() {
                comments.append(contentsOf: try collectOldRedditComments(container: child, depth: depth + 1))
            }
        }
        return comments
    }
}

private struct DefuddleMastodonExtractor: DefuddleSiteExtractor {
    let extractorType = "mastodon"

    func canExtract(document: Document, url: URL) throws -> Bool {
        guard regexMatch(url.absoluteString, pattern: #"/@[^/]+/\d+"#) else { return false }
        return try document.select(".detailed-status__wrapper, .status__wrapper").first() != nil
    }

    func extract(document: Document, url: URL, options: DefuddleOptions) throws -> DefuddleExtraction {
        guard let mainPost = try document.select(".detailed-status__wrapper").first() else {
            return DefuddleExtraction(extractorType: extractorType, contentHTML: "", title: nil, author: nil, published: nil, site: "Mastodon", description: nil, image: nil, language: nil)
        }

        let fullHandle = try mainPost.select(".display-name__account").first()?.text().replacingOccurrences(of: "@", with: "") ?? ""
        let displayName = try mainPost.select(".display-name__html").first()?.text() ?? fullHandle
        let siteName = firstText(document, selectors: ["meta[property='og:site_name']"]) ?? "Mastodon"
        let published = firstAttr(mainPost, selectors: ["time[datetime]"], attr: "datetime") ?? ""

        let postContent = try mastodonContentHTML(wrapper: mainPost)
        let repliesHTML: String
        if options.includeReplies {
            let replies = try document.select(".status__wrapper").array().dropFirst()
            let comments = try replies.map { wrapper -> DefuddleComment in
                let handle = try wrapper.select(".display-name__account").first()?.text() ?? ""
                let name = try wrapper.select(".display-name__html").first()?.text() ?? handle
                let date = isoDay(try wrapper.select("time[datetime]").first()?.attr("datetime") ?? "")
                let permalink = try wrapper.select("a.status__relative-time[href]").first()?.attr("href").nonEmpty
                let content = try mastodonContentHTML(wrapper: wrapper)
                return .init(author: name, date: date, contentHTML: content, depth: 0, score: nil, url: permalink)
            }
            repliesHTML = buildDefuddleCommentHTML(comments, sectionTitle: "Replies")
        } else {
            repliesHTML = ""
        }

        let title = displayName.isEmpty ? "Post on \(siteName)" : "Post by \(displayName) on \(siteName)"

        return DefuddleExtraction(
            extractorType: extractorType,
            contentHTML: buildDefuddleContentHTML(kind: "mastodon", bodyHTML: postContent, commentsHTML: repliesHTML),
            title: title,
            author: displayName,
            published: published,
            site: siteName,
            description: strippedPreview(postContent),
            image: nil,
            language: nil,
            variables: [
                "title": title,
                "author": displayName,
                "site": siteName,
                "postAuthor": fullHandle
            ]
        )
    }

    private func mastodonContentHTML(wrapper: Element) throws -> String {
        var parts: [String] = []
        if let text = try wrapper.select(".status__content__text, .status__content").first() {
            parts.append(try text.html())
        }

        let images = try wrapper.select(".media-gallery__item-thumbnail[href]").array().compactMap { link -> String? in
            let href = try link.attr("href")
            guard !href.isEmpty else { return nil }
            let alt = try link.select("img").first()?.attr("alt") ?? ""
            return "<p><img src=\"\(htmlEscaped(href))\" alt=\"\(htmlEscaped(alt))\" /></p>"
        }
        parts.append(contentsOf: images)

        if let card = try wrapper.select("a.status-card[href]").first() {
            let href = try card.attr("href")
            let title = try card.select(".status-card__title").first()?.text() ?? href
            let description = try card.select(".status-card__description").first()?.text() ?? ""
            parts.append("<p><a href=\"\(htmlEscaped(href))\">\(htmlEscaped(title))</a></p>")
            if !description.isEmpty {
                parts.append("<p>\(htmlEscaped(description))</p>")
            }
        }

        return parts.joined(separator: "\n")
    }
}

private func firstText(_ root: Element, selectors: [String]) -> String? {
    for selector in selectors {
        if let element = try? root.select(selector).first(),
           let raw = try? element.text(),
           let text = raw.nonEmpty {
            return text
        }
    }
    return nil
}

private func firstText(_ document: Document, selectors: [String]) -> String? {
    for selector in selectors {
        if let element = try? document.select(selector).first(),
           let raw = try? element.text(),
           let text = raw.nonEmpty {
            return text
        }
    }
    return nil
}

private func firstAttr(_ root: Element, selectors: [String], attr: String) -> String? {
    for selector in selectors {
        if let element = try? root.select(selector).first(),
           let raw = try? element.attr(attr),
           let value = raw.nonEmpty {
            return value
        }
    }
    return nil
}

private func firstAttr(_ document: Document, selectors: [String], attr: String) -> String? {
    for selector in selectors {
        if let element = try? document.select(selector).first(),
           let raw = try? element.attr(attr),
           let value = raw.nonEmpty {
            return value
        }
    }
    return nil
}

private func regexCapture(_ value: String, pattern: String) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
          match.numberOfRanges > 1,
          let range = Range(match.range(at: 1), in: value) else {
        return nil
    }
    return String(value[range])
}

private func regexMatch(_ value: String, pattern: String) -> Bool {
    (try? NSRegularExpression(pattern: pattern).firstMatch(in: value, range: NSRange(value.startIndex..., in: value))) != nil
}

private func isoDay(_ value: String) -> String {
    guard !value.isEmpty else { return "" }
    if value.count >= 10 {
        return String(value.prefix(10))
    }
    return value
}

private func strippedPreview(_ html: String) -> String {
    let plain = html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return String(plain.prefix(180))
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

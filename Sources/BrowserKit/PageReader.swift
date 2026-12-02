// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  PageReader.swift
//  Enchanted
//
//  Fetches web pages and extracts readable text for the web-search agentic
//  loop. Extractions are cached (with in-flight request coalescing) so the
//  model can page through long documents without refetching, repeated fetches
//  are instant, and top search hits can be speculatively prefetched.
//

import Foundation
import PDFKit
import FullTextRSS
import SwiftSoup

actor PageReader {
    static let shared = PageReader()

    /// A fetched page with its full extracted text. Callers window the text
    /// themselves — the cache keeps the whole extraction so continuation
    /// reads (`start_index`) never hit the network again.
    ///
    /// `structured` is set when the response was a JSON or delimited-text
    /// resource. Those go to RMATP instead of into the model's context: a
    /// 40 KB JSON payload windowed as text is exactly the failure mode the
    /// protocol exists to remove.
    struct Page: Sendable {
        let url: URL
        let finalURL: URL
        let text: String
        let fetchedAt: Date
        var structured: StructuredPayload?
    }

    struct StructuredPayload: Sendable {
        let kind: RMATPResourceKind
        let data: Data
    }

    enum PageError: LocalizedError {
        case unsupportedContentType(String)
        case httpStatus(Int)
        case newsIndexLink
        case emptyContent
        case accessChallenge

        var errorDescription: String? {
            switch self {
            case .unsupportedContentType(let type):
                return "Unsupported content type \"\(type)\" — only HTML, plain text, and PDF pages can be read."
            case .httpStatus(let code):
                return "Server returned HTTP \(code)."
            case .newsIndexLink:
                return "This is a Google News index link that only serves a JavaScript redirect. Search the article's headline with web_search and fetch the publisher's URL instead."
            case .accessChallenge:
                return "The site returned a browser verification challenge instead of page content. Try another source or open the URL in a browser."
            case .emptyContent:
                return "No readable content found on the page."
            }
        }
    }

    private var cache: [String: Page] = [:]
    private var inflight: [String: Task<Page, Error>] = [:]

    private let ttl: TimeInterval = 15 * 60
    private let maxCachedPages = 24
    /// Bound HTML parsing for unusually large pages. The resulting document
    /// explicitly warns when the source exceeds this limit.
    private static let maxHTMLBytes = 1_500_000
    /// Cap on cached extraction length — windowed reads page within this.
    private static let maxTextLength = 1_000_000

    /// HTTP seam — live URLSession by default, cassette record/replay for
    /// the harnesses and offline tests.
    private let transport: any HTTPTransport

    /// When a page extracts thin, run its scripts through the JS-free renderer and
    /// re-extract before giving up. On by default; the bound is `jsLimits`.
    private let transcriptProvider: (any YouTubeTranscriptProvider)?
    private let executesJavaScript: Bool
    private let jsLimits: EvaluationLimits

    init(transport: (any HTTPTransport)? = nil,
         executesJavaScript: Bool = true,
         jsLimits: EvaluationLimits = .default,
         transcriptProvider: (any YouTubeTranscriptProvider)? = nil) {
        self.transport = transport ?? URLSessionTransport.shared
        self.executesJavaScript = executesJavaScript
        self.jsLimits = jsLimits
        self.transcriptProvider = transcriptProvider
    }

    /// Returns the extracted page, serving from cache when fresh.
    /// `wasCached` lets callers charge fetch budgets only for network work.
    func page(for url: URL) async throws -> (page: Page, wasCached: Bool) {
        let key = cacheKey(url)
        if let hit = cache[key], Date().timeIntervalSince(hit.fetchedAt) < ttl {
            return (hit, true)
        }

        let task: Task<Page, Error>
        if let existing = inflight[key] {
            task = existing
        } else {
            task = Task { try await self.fetchAndExtract(url: url) }
            inflight[key] = task
        }

        // Only clear our own entry — a joiner resuming late must not evict a
        // newer in-flight task for the same URL.
        defer { if inflight[key] == task { inflight[key] = nil } }
        let page = try await task.value
        store(page, key: key)
        return (page, false)
    }

    /// Best-effort background warm-up of likely next fetches (top search
    /// results). Bounded, deduplicated against cache and in-flight work, and
    /// charged to no budget; failures are silently dropped.
    func prefetch(_ urls: [URL]) {
        for url in urls.prefix(3) {
            let key = cacheKey(url)
            guard cache[key] == nil, inflight[key] == nil, Self.isFetchable(url) else { continue }
            Task { _ = try? await self.page(for: url) }
        }
    }

    /// Google News article links are JS interstitials — not fetchable.
    static func isFetchable(_ url: URL) -> Bool {
        !(url.host?.hasSuffix("news.google.com") ?? false)
    }

    private func cacheKey(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.url?.absoluteString ?? url.absoluteString
    }

    private func store(_ page: Page, key: String) {
        cache[key] = page
        if cache.count > maxCachedPages {
            let oldest = cache.min { $0.value.fetchedAt < $1.value.fetchedAt }
            if let oldest { cache.removeValue(forKey: oldest.key) }
        }
    }

    // MARK: - Fetching + extraction (runs off the actor)

    private nonisolated func fetchAndExtract(url: URL) async throws -> Page {
        guard Self.isFetchable(url) else { throw PageError.newsIndexLink }

        var transcriptWarning: String?
        if let transcriptProvider, let videoID = VideoPageRecovery.videoID(for: url) {
            do {
                try Task.checkCancellation()
                if let transcript = try await transcriptProvider.transcript(for: videoID) {
                    try Task.checkCancellation()
                    let canonical = URL(string: "https://www.youtube.com/watch?v=" + videoID)!
                    let document = try transcript.document(for: videoID, url: canonical)
                    return Page(url: url, finalURL: canonical,
                                text: Self.boundedText(document.rendered(url: canonical)), fetchedAt: Date())
                }
                transcriptWarning = "No transcript was available from the configured provider; falling back to page content."
            } catch is CancellationError { throw CancellationError() }
            catch {
                transcriptWarning = "Transcript retrieval failed: \(error.localizedDescription.prefix(300)) Falling back to page content."
            }
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/pdf,text/plain;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let (data, response) = try await transport.data(for: request)
        let http = response as? HTTPURLResponse
        if let status = http?.statusCode, !(200..<300 ~= status) {
            throw PageError.httpStatus(status)
        }

        var finalURL = response.url ?? url
        let mimeType = (response.mimeType ?? "").lowercased()
        let text: String
        var structured: StructuredPayload?
        var fallbackBytesTruncated = false

        // PDFs are often served as octet-stream; the magic bytes are the
        // reliable signal.
        if mimeType.contains("pdf") || data.prefix(5) == Data("%PDF-".utf8) {
            text = try Self.extractPDF(data: data, url: finalURL)
        } else if FeedParser.looksLikeFeed(contentType: mimeType, data: data),
                  let feed = try? FeedParser.parse(data: data) {
            // A feed is not an article; report it as itself (link list) rather
            // than routing it into article extraction.
            text = Self.renderFeed(feed, url: finalURL)
        } else if let kind = RMATPResourceKind.detect(mimeType: mimeType, url: finalURL, sniff: data) {
            // Structured: hand the bytes to RMATP and keep a short text form
            // only as a fallback for callers that don't speak the protocol.
            structured = StructuredPayload(kind: kind, data: data)
            fallbackBytesTruncated = data.count > Self.maxTextLength * 4
            text = String(decoding: data.prefix(Self.maxTextLength * 4), as: UTF8.self)
        } else if mimeType.isEmpty || mimeType.contains("html") || mimeType.contains("xml") {
            // Charset-aware decode (header charset → meta sniff → fallbacks)
            // instead of assuming UTF-8; mojibake poisons everything after.
            let contentTypeHeader = http?.value(forHTTPHeaderField: "Content-Type")
            let html = HttpClient.decodeBody(data.prefix(Self.maxHTMLBytes), contentTypeHeader: contentTypeHeader)
            if Self.isAccessChallenge(html) { throw PageError.accessChallenge }
            var extracted = await extractHTMLPipeline(html: html, url: finalURL, allowAlternate: true)
            if let transcriptWarning { extracted.document.warnings.append(transcriptWarning) }
            if data.count > Self.maxHTMLBytes {
                extracted.document.warnings.append("HTML source exceeded the \(Self.maxHTMLBytes)-byte extraction limit; later content may be missing.")
            }
            text = extracted.document.rendered(url: extracted.url)
            finalURL = extracted.url
        } else if mimeType.hasPrefix("text/") {
            text = HttpClient.decodeBody(data, contentTypeHeader: http?.value(forHTTPHeaderField: "Content-Type"))
        } else {
            throw PageError.unsupportedContentType(mimeType)
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PageError.emptyContent }

        return Page(
            url: url,
            finalURL: finalURL,
            text: Self.boundedText(trimmed, byteTruncated: fallbackBytesTruncated),
            fetchedAt: Date(),
            structured: structured
        )
    }

    private static func boundedText(_ text: String, byteTruncated: Bool = false) -> String {
        guard byteTruncated || text.count > maxTextLength else { return text }
        let notice = "\n\n[Content truncated at the \(maxTextLength)-character extraction limit. Later content is not available in this cached document.]"
        return String(text.prefix(maxTextLength - notice.count)) + notice
    }

    /// HTML extraction pipeline: FiveFilters → payload recovery → Defuddle,
    /// with a one-shot AMP-alternate retry when the whole chain comes back
    /// thin, and the JS-shell warning as the last resort.
    private nonisolated func extractHTMLPipeline(html: String, url: URL, allowAlternate: Bool) async -> (document: ExtractedDocument, url: URL) {
        if let dataURL = DocCRecovery.dataURL(html: html, pageURL: url) {
            var request = URLRequest(url: dataURL, timeoutInterval: 12)
            request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await transport.data(for: request), data.count <= Self.maxHTMLBytes,
               let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let document = DocCRecovery.document(data: data, pageURL: url) {
                return (document, url)
            }
        }
        var document = Self.extractHTMLDocument(html: html, url: url)
        if document.kind == "video" { return (document, url) }

        // Surface a declared feed alternate: on index/listing pages it is the
        // better next fetch, and it costs one front-matter line.
        if let feed = FeedParser.discoverFeedURL(inHTML: html, baseURL: url) {
            document.feedURL = feed.absoluteString
        }

        if document.isThin, allowAlternate {
            // Redirect stub pages (meta refresh / location.replace) — the page
            // itself says it is not the content. Follow once.
            if let target = Self.redirectTargetURL(inHTML: html, baseURL: url),
               let alternate = try? await fetchAlternateHTML(target) {
                var redirected = await extractHTMLPipeline(html: alternate.html, url: alternate.url, allowAlternate: false)
                redirected.document.warnings.append("Followed the page's redirect stub to \(alternate.url.absoluteString).")
                if alternate.truncated {
                    redirected.document.warnings.append("HTML source exceeded the \(Self.maxHTMLBytes)-byte extraction limit; later content may be missing.")
                }
                // Keep the destination even when it is another app shell, so
                // callers don't mistake the original redirect for the document.
                return redirected
            }

            // One extra request to a script-free AMP rendering beats anything
            // an execution tier could do (spec §5.4). Single hop, never
            // recursive.
            if let amp = Self.ampAlternateURL(inHTML: html, baseURL: url),
               let alternate = try? await fetchAlternateHTML(amp) {
                var ampDocument = Self.extractHTMLDocument(html: alternate.html, url: alternate.url)
                if !ampDocument.isThin {
                    if alternate.truncated {
                        ampDocument.warnings.append("HTML source exceeded the \(Self.maxHTMLBytes)-byte extraction limit; later content may be missing.")
                    }
                    ampDocument.extractor += "+amp"
                    ampDocument.warnings.append("Content recovered via the page's AMP alternate.")
                    return (ampDocument, url)
                }
            }
        }

        // JS execution tier: the static chain gave up, so run the page's own
        // scripts against a minimal DOM (no JavaScriptCore) and re-extract the
        // mutated document. Only for the top-level page, and bounded.
        // Fire when static extraction is thin, or when it's only modest and the page
        // has content-generating scripts (a boilerplate shell whose real content is
        // written by JS — e.g. an inline `document.write`/`innerHTML` render — can
        // land just over the thin line on nav/footer text alone).
        let staticLength = document.body.trimmingCharacters(in: .whitespacesAndNewlines).count
        let worthRunning = document.isThin || (staticLength < 600 && Self.hasContentGeneratingScripts(html))
        var jsScriptsRun: Int? = nil // nil = the tier never ran; ≥0 = it ran and this many scripts executed
        if worthRunning, executesJavaScript, allowAlternate {
            let render = await JSRenderer.render(html: html, url: url, transport: transport, limits: jsLimits)
            jsScriptsRun = render.scriptsRun
            if render.scriptsRun > 0 {
                var rendered = Self.extractHTMLDocument(html: render.html, url: url)
                let renderedLength = rendered.body.trimmingCharacters(in: .whitespacesAndNewlines).count
                // Adopt only if it's substantial and — when the static extraction was
                // not itself thin — meaningfully larger, so a decent static result is
                // never replaced by a similar or worse JS render.
                if !rendered.isThin, document.isThin || renderedLength >= staticLength + 300 {
                    rendered.extractor += "+jsdom"
                    let scripts = render.scriptsRun == 1 ? "1 script" : "\(render.scriptsRun) scripts"
                    rendered.warnings.append("Content recovered by running the page's \(scripts) in the JS-free renderer.")
                    if let firstIssue = render.diagnostics.first {
                        rendered.warnings.append("Renderer note: \(firstIssue)")
                    }
                    if let feed = FeedParser.discoverFeedURL(inHTML: html, baseURL: url) {
                        rendered.feedURL = feed.absoluteString
                    }
                    return (rendered, url)
                }
            }
        }

        if document.isThin {
            var warning = "Extraction found almost no text — this page is likely rendered with JavaScript."
            // Only claim we ran scripts if the tier actually executed some; a
            // script-less shell (or a skipped run) shouldn't imply otherwise.
            if let ran = jsScriptsRun, ran > 0 {
                let scripts = ran == 1 ? "its 1 script" : "its \(ran) scripts"
                warning += " Running \(scripts) did not produce readable content either."
            }
            document.warnings.append(warning)
            // Kept inline too so the model sees it even when skimming.
            document.body += "\n\n[\(warning) Try a different result for this content.]"
        }
        return (document, url)
    }

    /// One pass of the extractor chain over already-decoded HTML.
    static func extractHTMLDocument(html: String, url: URL) -> ExtractedDocument {
        if let video = VideoPageRecovery.extract(html: html, url: url) { return video }
        // 0. Pages a dedicated Defuddle site extractor claims (GitHub
        //    issues/PRs, Reddit, Mastodon) — purpose-built beats generic.
        if Defuddle.hasDedicatedExtractor(html: html, url: url),
           let document = Self.defuddleDocument(html: html, url: url),
           !document.isThin {
            return document
        }

        if let specification = SemanticPageRecovery.specification(html: html, url: url) {
            return specification
        }
        let payload = PayloadRecovery.recover(html: html, url: url)
        // Typed recipes contain the actual ingredients and instructions, even
        // when generic extraction has already found a substantial introduction.
        if let payload, payload.source == "payload/json-ld/recipe", payload.hasSubstantialBody,
           let body = payload.bodyText {
            return ExtractedDocument(title: payload.title, author: payload.author,
                                     published: payload.published, description: payload.description,
                                     extractor: payload.source, body: body)
        }
        // LaTeXML's document is explicit semantic content. Readability scoring
        // otherwise mistakes a dense results table for the entire research paper.
        if html.contains("ltx_document"), let parsed = try? SwiftSoup.parse(html, url.absoluteString),
           let article = try? parsed.select("article.ltx_document").first(),
           let markup = try? article.html(),
           let body = try? DefuddleMarkdownRenderer.render(html: markup, baseURL: url), body.count >= 200 {
            return ExtractedDocument(title: try? parsed.title(), extractor: "semantic/latexml", body: body)
        }

        // 1. FiveFilters (site rules → autodetect → Readability). Wins when it
        //    finds enough: hand-written XPath preserves structure that payload
        //    plain text loses. Payload recovery backfills missing metadata.
        if var document = FullTextExtraction.extract(html: html, url: url) {
            if let semantic = SemanticPageRecovery.recover(html: html, url: url, currentBodyLength: document.body.count) {
                return semantic
            }
            if document.title == nil || document.author == nil || document.published == nil {
                if let payload {
                    document.mergeMetadata(title: payload.title, author: payload.author,
                                           published: payload.published, description: payload.description)
                }
            }
            return document
        }

        if let semantic = SemanticPageRecovery.recover(html: html, url: url, currentBodyLength: 0) {
            return semantic
        }

        // 2. Server-serialized payloads (JSON-LD articleBody, __NEXT_DATA__,
        //    state objects) — rescues most "JS-rendered" pages statically.
        if let payload, payload.hasSubstantialBody {
            var body = ""
            if let markup = payload.bodyHTML {
                body = (try? DefuddleMarkdownRenderer.render(html: markup, baseURL: url)) ?? markup
            } else if let text = payload.bodyText {
                body = text
            }
            body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let document = ExtractedDocument(
                title: payload.title, author: payload.author,
                published: payload.published, description: payload.description,
                extractor: payload.source, body: body
            )
            if !document.isThin { return document }
        }

        // 3. Defuddle generic extraction.
        if var document = Self.defuddleDocument(html: html, url: url) {
            if let payload {
                document.mergeMetadata(title: payload.title, author: payload.author,
                                       published: payload.published, description: payload.description)
            }
            return document
        }

        return ExtractedDocument(extractor: "none", body: "")
    }

    private static func defuddleDocument(html: String, url: URL) -> ExtractedDocument? {
        guard let parsed = try? Defuddle.parse(
            html: html,
            url: url,
            options: DefuddleOptions(
                debug: false,
                markdown: true,
                separateMarkdown: true,
                removeExactSelectors: true,
                removePartialSelectors: true,
                removeImages: true,     // skip image tags in LLM context
                removeHiddenElements: true,
                removeLowScoring: true,
                removeSmallImages: true,
                standardize: true,
                removeContentPatterns: true
            )
        ) else { return nil }

        var extractor = "defuddle"
        if let type = parsed.extractorType, !type.isEmpty {
            extractor += "/\(type)"
        }
        return ExtractedDocument(
            title: parsed.title.isEmpty ? nil : parsed.title,
            author: parsed.author.isEmpty ? nil : parsed.author,
            published: parsed.published.isEmpty ? nil : parsed.published,
            description: parsed.description.isEmpty ? nil : parsed.description,
            extractor: extractor,
            body: firstNonBlank(parsed.contentMarkdown, parsed.content) ?? ""
        )
    }

    /// Explicit client-side redirect target: `<meta http-equiv="refresh">`
    /// (matched on raw HTML — it often hides inside `<noscript>`) or a
    /// literal `location.replace("…")`/`location.href = "…"` stub. Only
    /// consulted for thin pages, and followed a single hop.
    /// Whether the page's scripts look like they build DOM content — the signal
    /// that the JS tier is worth running even when static extraction landed just
    /// over the thin line (a JS-rendered shell with real nav/footer text).
    static func hasContentGeneratingScripts(_ html: String) -> Bool {
        let markers = ["document.write", "innerHTML", "appendChild", "insertAdjacentHTML", "createElement", "createTextNode"]
        return markers.contains { html.contains($0) }
    }

    static func redirectTargetURL(inHTML html: String, baseURL: URL) -> URL? {
        func resolve(_ raw: String) -> URL? {
            let target = raw.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            guard !target.isEmpty,
                  let resolved = URL(string: target, relativeTo: baseURL)?.absoluteURL,
                  resolved != baseURL,
                  resolved.scheme == "https" || resolved.scheme == "http"
            else { return nil }
            return resolved
        }

        let range = NSRange(html.startIndex..., in: html)
        let metaPattern = "http-equiv=[\"']?refresh[\"']?[^>]*content\\s*=\\s*[\"']?[^\"'>]*?url\\s*=\\s*([^\"'>\\s;]+)"
        if let regex = try? NSRegularExpression(pattern: metaPattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: html, range: range),
           let group = Range(match.range(at: 1), in: html),
           let url = resolve(String(html[group])) {
            return url
        }
        let scriptPattern = "(?:window\\.|document\\.)?location(?:\\.href\\s*=|\\.replace\\s*\\(|\\.assign\\s*\\(|\\s*=)\\s*[\"']([^\"']+)[\"']"
        if let regex = try? NSRegularExpression(pattern: scriptPattern, options: .caseInsensitive),
           let match = regex.firstMatch(in: html, range: range),
           let group = Range(match.range(at: 1), in: html),
           let url = resolve(String(html[group])) {
            return url
        }
        return nil
    }

    /// `<link rel="amphtml">` target, resolved absolute, when it differs from
    /// the page itself.
    static func ampAlternateURL(inHTML html: String, baseURL: URL) -> URL? {
        guard html.range(of: "amphtml", options: .caseInsensitive) != nil,
              let document = try? SwiftSoup.parse(html, baseURL.absoluteString),
              let link = try? document.select("link[rel=amphtml]").first(),
              let href = try? link.attr("href"), !href.isEmpty,
              let resolved = URL(string: href, relativeTo: baseURL)?.absoluteURL,
              resolved != baseURL,
              resolved.scheme == "https" || resolved.scheme == "http"
        else { return nil }
        return resolved
    }

    private nonisolated func fetchAlternateHTML(_ url: URL) async throws -> (html: String, url: URL, truncated: Bool) {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.data(for: request)
        let http = response as? HTTPURLResponse
        if let status = http?.statusCode, !(200..<300 ~= status) {
            throw PageError.httpStatus(status)
        }
        let html = HttpClient.decodeBody(data.prefix(Self.maxHTMLBytes),
                                         contentTypeHeader: http?.value(forHTTPHeaderField: "Content-Type"))
        if Self.isAccessChallenge(html) { throw PageError.accessChallenge }
        return (html, response.url ?? url, data.count > Self.maxHTMLBytes)
    }

    /// A successful HTTP response can still be an interstitial. Match known
    /// challenge titles together with their markup rather than treating any
    /// mention of JavaScript or access control in an article as a block.
    static func isAccessChallenge(_ html: String) -> Bool {
        guard let document = try? SwiftSoup.parse(html),
              let title = try? document.title().lowercased() else { return false }
        if title == "client challenge" { return html.contains("/_fs-ch-") }
        if title == "just a moment..." || title == "just a moment…" {
            return html.contains("cf-chl-") || html.contains("/cdn-cgi/challenge-platform/")
        }
        return false
    }

    /// Render a feed as a link-list document (spec §8.2: report non-prose
    /// responses as themselves).
    static func renderFeed(_ feed: ParsedFeed, url: URL) -> String {
        var document = ExtractedDocument(
            title: feed.title,
            description: feed.descriptionText,
            kind: "feed",
            extractor: "feedparser",
            body: ""
        )
        document.warnings.append("This URL is a feed, not an article. Fetch an item's link for its full content.")

        var lines: [String] = []
        for item in feed.items.prefix(25) {
            let title = item.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            var line = "- "
            if let permalink = item.permalink {
                line += "[\(title ?? permalink)](\(permalink))"
            } else {
                line += title ?? "(untitled)"
            }
            if let date = item.date {
                line += " — \(date.formatted(.iso8601))"
            }
            lines.append(line)
            if let raw = item.descriptionHTML ?? item.contentHTML {
                let text = ((try? SwiftSoup.parse(raw).text()) ?? raw)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    lines.append("  \(text.prefix(200))")
                }
            }
        }
        document.body = lines.joined(separator: "\n")
        return document.rendered(url: url)
    }

    private static func extractPDF(data: Data, url: URL) throws -> String {
        guard let pdf = PDFDocument(data: data), let content = pdf.string else {
            throw PageError.emptyContent
        }

        let attributes = pdf.documentAttributes
        var document = ExtractedDocument(
            title: attributes?[PDFDocumentAttribute.titleAttribute] as? String,
            author: attributes?[PDFDocumentAttribute.authorAttribute] as? String,
            kind: "pdf",
            extractor: "pdfkit",
            body: content
        )
        if document.title?.isEmpty != false { document.title = nil }
        if document.author?.isEmpty != false { document.author = nil }
        if pdf.pageCount > 0 {
            document.warnings.append("PDF text in reading order across \(pdf.pageCount) pages; layout not reconstructed.")
        }
        return document.rendered(url: url)
    }

    private static func firstNonBlank(_ values: String?...) -> String? {
        for value in values {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return nil
    }
}

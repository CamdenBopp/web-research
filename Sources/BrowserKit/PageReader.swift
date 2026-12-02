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
    struct Page: Sendable, Codable {
        let url: URL
        let finalURL: URL
        let text: String
        let fetchedAt: Date
        var document: ResearchDocument
        var expiresAt: Date
        var cacheable: Bool
        var wasRevalidated: Bool = false
        var structured: StructuredPayload?
        var memoryCost: Int {
            text.utf8.count + document.body.utf8.count + (structured?.data.count ?? 0) +
                document.citations.reduce(4096) { $0 + $1.quote.utf8.count + 512 }
        }
    }

    struct StructuredPayload: Sendable, Codable {
        let kind: RMATPResourceKind
        let data: Data
    }

    typealias PageError = ResearchError

    private struct Flight {
        let id: UUID
        let task: Task<Page, Error>
        var waiters: Set<UUID>
    }
    private var cache: [String: Page] = [:]
    private var inflight: [String: Flight] = [:]
    private let options: ResearchOptions
    private let diskCache: ResearchDiskCache?
    private let transport: any HTTPTransport
    private let requestLimiter: ResearchLimiter
    private let transcriptProvider: (any YouTubeTranscriptProvider)?
    private let executesJavaScript: Bool
    private let jsLimits: EvaluationLimits

    init(transport: (any HTTPTransport)? = nil, executesJavaScript: Bool? = nil,
         jsLimits: EvaluationLimits = .default, transcriptProvider: (any YouTubeTranscriptProvider)? = nil,
         options: ResearchOptions = .init(), limiter: ResearchLimiter? = nil) {
        self.options = options
        let requestLimiter = limiter ?? ResearchLimiter(total: max(1, options.maximumConcurrentRequests), perHost: max(1, options.maximumRequestsPerHost))
        self.requestLimiter = requestLimiter
        self.transport = ResearchTransport(wrapped: transport ?? URLSessionTransport(), options: options, limiter: requestLimiter)
        self.executesJavaScript = executesJavaScript ?? options.executesJavaScript
        self.jsLimits = jsLimits; self.transcriptProvider = transcriptProvider
        self.diskCache = options.diskCacheDirectory.map { ResearchDiskCache(directory: $0, maximumBytes: options.maximumDiskCacheBytes, namespace: options.cacheNamespace) }
    }

    func page(for url: URL) async throws -> (page: Page, wasCached: Bool) {
        try options.validate(); try Task.checkCancellation()
        let key = cacheKey(url)
        var previous = cache[key]
        if previous == nil, canPersist(url) { previous = await diskCache?.load(key) }
        if let previous, previous.cacheable,
           Date() < min(previous.expiresAt, previous.document.http.validatedAt.addingTimeInterval(options.cacheLifetime)) {
            remember(previous, key: key)
            return (previous, true)
        }
        let waiter = UUID()
        let flightID: UUID
        let task: Task<Page, Error>
        if var flight = inflight[key] {
            flight.waiters.insert(waiter); inflight[key] = flight
            flightID = flight.id; task = flight.task
        } else {
            flightID = UUID()
            let prior = previous
            task = Task { try await self.fetchAndExtract(url: url, previous: prior) }
            inflight[key] = Flight(id: flightID, task: task, waiters: [waiter])
        }
        do {
            let page = try await researchDeadline(options.operationTimeout) { try await task.value }
            try Task.checkCancellation()
            // A cancelled older flight cannot overwrite a newer fetch's cache.
            if inflight[key]?.id == flightID {
                if cache[key]?.document.http.validatedAt != page.document.http.validatedAt {
                    if page.cacheable {
                        remember(page, key: key)
                        if canPersist(url) { await diskCache?.store(page, key: key) }
                    } else { cache[key] = nil; await diskCache?.remove(key) }
                }
            }
            finishWaiter(waiter, key: key, flightID: flightID)
            return (page, page.wasRevalidated)
        } catch {
            finishWaiter(waiter, key: key, flightID: flightID)
            throw error
        }
    }
    private func finishWaiter(_ waiter: UUID, key: String, flightID: UUID) {
        guard var flight = inflight[key], flight.id == flightID else { return }
        flight.waiters.remove(waiter)
        if flight.waiters.isEmpty { flight.task.cancel(); inflight[key] = nil }
        else { inflight[key] = flight }
    }
    func clearCache() async { cache.removeAll(); await diskCache?.clear() }
    func cacheDiagnostics() async -> [String] { await diskCache?.diagnostics ?? [] }
    func prefetch(_ urls: [URL]) {
        for url in urls.prefix(3) where Self.isFetchable(url) {
            guard cache[cacheKey(url)] == nil, inflight[cacheKey(url)] == nil else { continue }
            Task { _ = try? await self.page(for: url) }
        }
    }
    static func isFetchable(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return !(host == "news.google.com" || host.hasSuffix(".news.google.com"))
    }
    private func cacheKey(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false); components?.fragment = nil
        let provider = VideoPageRecovery.videoID(for: url) != nil && transcriptProvider != nil
            ? "|transcript:" + (transcriptProvider?.cacheIdentifier ?? "memory-only") : ""
        return options.extractionIdentity + provider + "|" + (components?.url?.absoluteString ?? url.absoluteString)
    }
    private func canPersist(_ url: URL) -> Bool {
        !(VideoPageRecovery.videoID(for: url) != nil && transcriptProvider != nil && transcriptProvider?.cacheIdentifier == nil)
    }
    private func remember(_ page: Page, key: String) {
        cache[key] = nil
        guard options.maximumMemoryCacheEntries > 0, page.memoryCost <= options.maximumMemoryCacheBytes else { return }
        cache[key] = page
        while cache.count > options.maximumMemoryCacheEntries || cache.values.reduce(0, { $0 + $1.memoryCost }) > options.maximumMemoryCacheBytes,
              let oldest = cache.min(by: { $0.value.document.http.validatedAt < $1.value.document.http.validatedAt }) {
            cache[oldest.key] = nil
        }
    }

    // MARK: - Fetching + extraction (runs off the actor)

    private nonisolated func fetchAndExtract(url: URL, previous: Page?) async throws -> Page {
        try Task.checkCancellation()
        guard Self.isFetchable(url) else { throw PageError.newsIndexLink }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw URLError(.unsupportedURL) }
        var transcriptWarning: String?
        if let transcriptProvider, let videoID = VideoPageRecovery.videoID(for: url) {
            do {
                let transcript = try await researchDeadline(options.requestTimeout) {
                    try await self.requestLimiter.run(host: "www.youtube.com") { try await transcriptProvider.transcript(for: videoID) }
                }
                if let transcript {
                    try Task.checkCancellation()
                    let canonical = URL(string: "https://www.youtube.com/watch?v=" + videoID)!
                    return makePage(extracted: try transcript.document(for: videoID, url: canonical),
                                    requestedURL: url, finalURL: canonical, response: nil)
                }
                transcriptWarning = "No transcript was available from the configured provider; falling back to page content."
            } catch is CancellationError { throw CancellationError() }
            catch { transcriptWarning = "Transcript retrieval failed: \(error.localizedDescription.prefix(300)) Falling back to page content." }
        }
        var request = URLRequest(url: url, timeoutInterval: options.requestTimeout)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/pdf,text/plain;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let etag = previous?.document.http.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        else if let modified = previous?.document.http.lastModified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        let http = response as? HTTPURLResponse
        if http?.statusCode == 304 {
            guard var previous else { throw ResearchError.invalidNotModifiedResponse }
            previous.document.http = .from(http, at: Date(), previous: previous.document.http)
            previous.expiresAt = previous.document.http.expires(lifetime: options.cacheLifetime)
            previous.cacheable = previous.document.http.mayStore
            previous.wasRevalidated = true
            return previous
        }
        if let status = http?.statusCode, !(200..<300 ~= status) { throw PageError.httpStatus(status) }
        var finalURL = response.url ?? url
        let mimeType = (response.mimeType ?? "").lowercased()
        var extracted: ExtractedDocument
        var structured: StructuredPayload?
        var frontMatter = true
        var truncated = false
        var validatorsAreValid = true
        var mayStore = true
        var compositeExpiry: Date?
        if mimeType.contains("pdf") || data.prefix(5) == Data("%PDF-".utf8) {
            extracted = try Self.extractPDF(data: data, url: finalURL)
        } else if FeedParser.looksLikeFeed(contentType: mimeType, data: data), let feed = try? FeedParser.parse(data: data) {
            extracted = Self.feedDocument(feed, url: finalURL)
        } else if let kind = RMATPResourceKind.detect(mimeType: mimeType, url: finalURL, sniff: data) {
            structured = StructuredPayload(kind: kind, data: data)
            truncated = data.count > options.maximumDocumentCharacters * 4
            extracted = ExtractedDocument(kind: kind.rawValue, extractor: "structured/" + kind.rawValue,
                body: String(decoding: data.prefix(options.maximumDocumentCharacters * 4), as: UTF8.self))
            frontMatter = false
        } else if mimeType.isEmpty || mimeType.contains("html") || mimeType.contains("xml") {
            let html = HttpClient.decodeBody(data.prefix(options.maximumHTMLBytes), contentTypeHeader: http?.value(forHTTPHeaderField: "Content-Type"))
            if Self.isAccessChallenge(html) { throw PageError.accessChallenge }
            let result = await extractHTMLPipeline(html: html, url: finalURL, allowAlternate: true)
            extracted = result.document; finalURL = result.url; mayStore = result.mayStore; compositeExpiry = result.expiresAt
            if let transcriptWarning { extracted.warnings.append(transcriptWarning) }
            if data.count > options.maximumHTMLBytes {
                extracted.warnings.append("HTML source exceeded the \(options.maximumHTMLBytes)-byte extraction limit; later content may be missing.")
            }
            validatorsAreValid = finalURL == response.url && !extracted.extractor.hasPrefix("payload/docc") &&
                !extracted.extractor.contains("+amp") && !extracted.extractor.contains("+jsdom")
        } else if mimeType.hasPrefix("text/") {
            extracted = ExtractedDocument(kind: "text", extractor: "plain-text",
                body: HttpClient.decodeBody(data, contentTypeHeader: http?.value(forHTTPHeaderField: "Content-Type")))
            frontMatter = false
        } else { throw PageError.unsupportedContentType(mimeType) }
        try Task.checkCancellation()
        guard !extracted.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw PageError.emptyContent }
        return makePage(extracted: extracted, requestedURL: url, finalURL: finalURL, response: http,
                        structured: structured, frontMatter: frontMatter, byteTruncated: truncated, validatorsAreValid: validatorsAreValid, mayStore: mayStore, compositeExpiry: compositeExpiry)
    }

    private nonisolated func makePage(extracted input: ExtractedDocument, requestedURL: URL, finalURL: URL,
        response: HTTPURLResponse?, structured: StructuredPayload? = nil, frontMatter: Bool = true,
        byteTruncated: Bool = false, validatorsAreValid: Bool = true, mayStore: Bool = true, compositeExpiry: Date? = nil) -> Page {
        var extracted = input
        extracted.body = extracted.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = options.maximumDocumentCharacters
        let original = frontMatter ? extracted.rendered(url: finalURL) : extracted.body
        if byteTruncated || original.count > limit {
            let warning = "Content truncated at the \(limit)-character extraction limit. Later content is not available in this cached document."
            extracted.warnings.append(warning)
            let notice = "\n\n[" + warning + "]"
            var empty = extracted; empty.body = ""
            let overhead = frontMatter ? empty.rendered(url: finalURL).count : 0
            let prefix = String(extracted.body.prefix(max(0, limit - overhead - notice.count)))
            let boundary = prefix.utf16.count
            extracted.citationSpans = extracted.citationSpans.compactMap { span in
                guard span.range.lowerBound < boundary else { return nil }
                var span = span; span.range = .init(lowerBound: span.range.lowerBound, upperBound: min(boundary, span.range.upperBound)); return span
            }
            extracted.body = prefix + notice
            extracted.evidenceUTF16Limit = boundary
        }
        let date = Date()
        var metadata = ResearchHTTPMetadata.from(response, at: date)
        if !validatorsAreValid { metadata.etag = nil; metadata.lastModified = nil }
        if !mayStore || response?.value(forHTTPHeaderField: "Vary")?.trimmingCharacters(in: .whitespaces) == "*" {
            metadata.cacheControl = "no-store"
        }
        let document = ResearchDocument(extracted: extracted, requestedURL: requestedURL, url: finalURL, fetchedAt: date, http: metadata)
        let text = frontMatter ? extracted.rendered(url: finalURL) : extracted.body
        return Page(url: requestedURL, finalURL: finalURL, text: String(text.prefix(limit)), fetchedAt: date,
                    document: document, expiresAt: min(metadata.expires(lifetime: options.cacheLifetime,
                        age: Double(response?.value(forHTTPHeaderField: "Age") ?? "") ?? 0), compositeExpiry ?? .distantFuture),
                    cacheable: metadata.mayStore, structured: structured)
    }

    /// HTML extraction pipeline: FiveFilters → payload recovery → Defuddle,
    /// with a one-shot AMP-alternate retry when the whole chain comes back
    /// thin, and the JS-shell warning as the last resort.
    private nonisolated func extractHTMLPipeline(html: String, url: URL, allowAlternate: Bool) async -> (document: ExtractedDocument, url: URL, mayStore: Bool, expiresAt: Date?) {
        if let dataURL = DocCRecovery.dataURL(html: html, pageURL: url) {
            var request = URLRequest(url: dataURL, timeoutInterval: options.requestTimeout)
            request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            if let (data, response) = try? await transport.data(for: request), data.count <= options.maximumHTMLBytes,
               let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let document = DocCRecovery.document(data: data, pageURL: url) {
                let metadata = ResearchHTTPMetadata.from(http, at: Date())
                return (document, url, metadata.mayStore, metadata.expires(lifetime: options.cacheLifetime, age: Double(http.value(forHTTPHeaderField: "Age") ?? "") ?? 0))
            }
        }
        var document = Self.extractHTMLDocument(html: html, url: url)
        if document.kind == "video" { return (document, url, true, nil) }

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
                redirected.mayStore = redirected.mayStore && alternate.mayStore
                redirected.expiresAt = min(redirected.expiresAt ?? .distantFuture, alternate.expiresAt)
                redirected.document.warnings.append("Followed the page's redirect stub to \(alternate.url.absoluteString).")
                if alternate.truncated {
                    redirected.document.warnings.append("HTML source exceeded the \(options.maximumHTMLBytes)-byte extraction limit; later content may be missing.")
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
                        ampDocument.warnings.append("HTML source exceeded the \(options.maximumHTMLBytes)-byte extraction limit; later content may be missing.")
                    }
                    ampDocument.extractor += "+amp"
                    ampDocument.warnings.append("Content recovered via the page's AMP alternate.")
                    return (ampDocument, alternate.url, alternate.mayStore, alternate.expiresAt)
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
            let cachePolicy = ResearchCachePolicy(lifetime: options.cacheLifetime)
            let render = await JSRenderer.render(html: html, url: url, transport: CachePolicyTransport(wrapped: transport, policy: cachePolicy), limits: jsLimits)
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
                    return (rendered, url, await cachePolicy.mayStore, await cachePolicy.expiresAt)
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
        return (document, url, true, nil)
    }

    /// One pass of the extractor chain over already-decoded HTML.
    static func extractHTMLDocument(html: String, url: URL) -> ExtractedDocument {
        var document = extractUnindexedHTMLDocument(html: html, url: url)
        if let parsed = try? SwiftSoup.parse(html, url.absoluteString), let headings = try? parsed.select("h1, h2, h3, h4, h5, h6") {
            document.mergeMetadata(title: try? parsed.title(),
                author: try? parsed.select("meta[name=author], meta[property=article:author]").first()?.attr("content"),
                published: try? parsed.select("meta[property=article:published_time], meta[name=date]").first()?.attr("content"),
                description: try? parsed.select("meta[name=description], meta[property=og:description]").first()?.attr("content"))
            document.headingAnchors = headings.compactMap { heading in
                guard let title = try? heading.text() else { return nil }
                let own = (try? heading.attr("id")) ?? ""
                let parent = (try? heading.parent()?.attr("id")) ?? ""
                let fragment = own.isEmpty ? parent : own
                return fragment.isEmpty ? nil : ExtractedHeadingAnchor(title: title, fragment: fragment)
            }
        }
        return document
    }
    private static func extractUnindexedHTMLDocument(html: String, url: URL) -> ExtractedDocument {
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

    private nonisolated func fetchAlternateHTML(_ url: URL) async throws -> (html: String, url: URL, truncated: Bool, mayStore: Bool, expiresAt: Date) {
        var request = URLRequest(url: url, timeoutInterval: options.requestTimeout)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, response) = try await transport.data(for: request)
        let http = response as? HTTPURLResponse
        if let status = http?.statusCode, !(200..<300 ~= status) {
            throw PageError.httpStatus(status)
        }
        let html = HttpClient.decodeBody(data.prefix(options.maximumHTMLBytes),
                                         contentTypeHeader: http?.value(forHTTPHeaderField: "Content-Type"))
        if Self.isAccessChallenge(html) { throw PageError.accessChallenge }
        let metadata = ResearchHTTPMetadata.from(http, at: Date())
        return (html, response.url ?? url, data.count > options.maximumHTMLBytes, metadata.mayStore,
                metadata.expires(lifetime: options.cacheLifetime, age: Double(http?.value(forHTTPHeaderField: "Age") ?? "") ?? 0))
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
    static func renderFeed(_ feed: ParsedFeed, url: URL) -> String { feedDocument(feed, url: url).rendered(url: url) }
    private static func feedDocument(_ feed: ParsedFeed, url: URL) -> ExtractedDocument {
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
        return document
    }

    private static func extractPDF(data: Data, url: URL) throws -> ExtractedDocument {
        guard let pdf = PDFDocument(data: data) else {
            throw PageError.emptyContent
        }

        var content = "", spans: [ExtractedCitationSpan] = []
        var offset = 0
        for index in 0..<pdf.pageCount {
            let text = (pdf.page(at: index)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if !content.isEmpty { content += "\n\n"; offset += 2 }
            content += text
            spans.append(ExtractedCitationSpan(range: .init(lowerBound: offset, upperBound: offset + text.utf16.count), pageNumber: index + 1))
            offset += text.utf16.count
        }
        guard !content.isEmpty else { throw PageError.emptyContent }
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
        document.citationSpans = spans
        return document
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

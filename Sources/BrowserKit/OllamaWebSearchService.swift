// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  OllamaWebSearchService.swift
//  Enchanted
//
//  Drives Gemma4:latest (and any Ollama model that declares `supportsWebSearch`)
//  through an agentic tool-calling loop: offers `web_search` (general / news /
//  academic, with recency filters) and `fetch_page` (readable extraction with
//  continuation paging) to the model via direct HTTP to Ollama's `/api/chat`
//  endpoint, since OllamaKit doesn't expose tool support.
//
//  Speed traits: engines run concurrently with a per-engine timeout, tool
//  calls within a turn execute in parallel, searches and page extractions are
//  cached (cache hits don't consume the turn's tool budget), and the top
//  search hits are speculatively prefetched so a follow-up fetch is instant.
//
//  Structured resources (JSON APIs, CSV) take the RMATP path instead of being
//  windowed as text: `fetch_page` returns a manifest of addressed fields, and
//  the model reads the data with `project_data`. See Sources/BrowserKit/RMATP.
//

import Foundation

// MARK: - Events

public enum OllamaSearchEvent: Sendable {
    /// Model is executing a web search — show the shimmer + accumulate favicons.
    case searchStarted(query: String)
    /// Domains extracted from search results — append to the favicon row.
    case domainsFound([String])
    /// Numbered sources the model just pulled in (search results + fetched
    /// pages) — accumulate for the message's Sources sheet and `[n]` links.
    case sourcesFound([WebSource])
    /// Text delta to stream into the assistant bubble.
    case textDelta(String)
}

// MARK: - Service

public final class OllamaWebSearchService: @unchecked Sendable {

    /// Shared instance so the engine registry and caches survive across turns.
    public static let shared = OllamaWebSearchService()

    private let pageReader: PageReader
    private let session: URLSession
    private let searchCache = SearchResultCache()

    /// Shared provider catalog: every engine retrieves real results or reports a failure.
    private let searchClient = SearXNGClient.makeDefault()

    public init(session: URLSession = .shared, transcriptProvider: (any YouTubeTranscriptProvider)? = nil) {
        self.session = session
        self.pageReader = transcriptProvider == nil ? PageReader.shared : PageReader(transcriptProvider: transcriptProvider)
    }

    // MARK: - Public API

    /// Run the agentic tool-calling loop for one user turn.
    /// Yields `OllamaSearchEvent`s; the stream is terminated (no more yields) when
    /// the model's final answer is complete or the loop hits its safety caps.
    public func stream(
        baseURL: URL,
        modelName: String,
        messages: [OllamaChatMessage]
    ) -> AsyncThrowingStream<OllamaSearchEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runLoop(
                        baseURL: baseURL,
                        modelName: modelName,
                        messages: messages,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Citation contract

    /// Pairs with the numbered tool results: the model cites with `[n]`
    /// markers only — the app renders them as tappable citations and shows
    /// the full source list, so model-written URLs are never needed.
    private static let citationContract = """
    You can research with web tools. Every citable search result and fetched page \
    in tool output carries a citation number like [1], [2], [3].

    Research rules:
    - Call web_search directly when current information is needed. Do not print a JSON tool request as your answer or ask the user to run it.
    - Preserve the user's source restrictions on every retry. For Reddit-only requests, choose engine reddit and scope a community with r/Subreddit. To browse its top posts, query only r/Subreddit with a recency window. If you retry through a general web engine, keep site:reddit.com in every query. Use only reddit.com sources; pages merely mentioning Reddit do not qualify.
    - Empty or failed searches are not evidence. Retry a shorter query while keeping source restrictions. If you still cannot find qualifying evidence, say so; do not silently broaden to other sites.
    - Search recency is a discovery filter, not proof of a post's date. For a two-week request, use month to discover candidates and verify their actual publication dates before including them.
    - Read promising results with fetch_page before making detailed claims. Distinguish snippets from verified page content.

    When you write your answer:
    - Cite sources inline by placing the matching number(s) directly after the claim they support, e.g. "A judge blocked the order. [3]" or "It was widely reported. [1][4]"
    - Use only numbers that appear in this turn's tool results — never invent numbers.
    - Do NOT write URLs or markdown links, and do NOT add a "Sources" section — the app turns your [n] markers into tappable citations and shows the full source list automatically.
    - The same rule applies inside ```relay surfaces: put [n] markers in text content; never put URLs in text nodes.

    Between searches, use the scratchpad tool to record what you found and which \
    [n] supports it, and to sketch how the answer should be structured. Your \
    reasoning is not carried from one tool call to the next — only tool results \
    are — so anything you do not write down there has to be re-derived from raw \
    results when you compose the reply. The scratchpad is private; the answer \
    itself still goes in your normal reply.

    When a fetched URL is structured data (a JSON API, a CSV), you get a field \
    manifest instead of the payload: every field has an integer address. Read it \
    with project_data by naming those addresses. Ask the runtime for formatting, \
    unit conversion, and time filtering rather than doing them yourself — it is \
    exact, and your arithmetic on raw values is not.
    """

    // MARK: - Budgets

    private let maxSearches = 6
    /// Scratchpad writes are free of network cost but not of loop turns, so
    /// they are capped like everything else — otherwise a model can spend the
    /// whole turn taking notes and never search.
    private let maxNotes = 6
    /// Hard cap so the model can't chain `fetch_page` indefinitely. Cache
    /// hits (repeat fetches, `start_index` continuations) are free.
    private let maxFetches = 5
    /// Safety valve on model↔tool round-trips per user turn. On the final
    /// turn no tools are offered, which forces a text answer.
    private let maxLoopTurns = 14
    /// Window size for search/fetch content handed back to the model.
    private let fetchWindowLength = 6_000
    /// RMATP calls are local, deterministic, and cheap — they hit no network
    /// and cost only the round trip. The cap exists to bound the loop, not to
    /// ration the protocol, so it sits well above the fetch budget.
    private let maxProjections = 12

    // MARK: - Agentic loop

    private func runLoop(
        baseURL: URL,
        modelName: String,
        messages: [OllamaChatMessage],
        continuation: AsyncThrowingStream<OllamaSearchEvent, Error>.Continuation
    ) async throws {
        var messages = messages
        var searchCount = 0
        var fetchCount = 0
        var projectionCount = 0
        var noteCount = 0
        /// The turn's scratchpad: somewhere for the model to park findings and
        /// draft structure between tool calls, so the final answer isn't
        /// reconstructed in one pass from a wall of raw search results. Local
        /// to this call, so it dies with the turn and never reaches the
        /// transcript — the tool messages carrying it aren't persisted either.
        var scratchpad = ""
        /// Structured resources ingested this turn. While this is empty the
        /// RMATP tools aren't offered at all, so the model never sees an
        /// operation it has nothing to use it on.
        var structuredResources: [ResourceID] = []
        /// One numbering space per user turn: every citable search result or
        /// fetched page gets a stable `[n]` the model can cite inline.
        let registry = CitationRegistry()

        // §8.2: evaluation time is pinned once for the whole turn. Every
        // time-relative predicate and derived field in every projection this
        // turn observes the same instant, so a repair turn cannot silently
        // drift past a period boundary relative to the request it repairs.
        let turnContext = PresentationContext(
            locale: Locale.current.identifier.replacingOccurrences(of: "_", with: "-"),
            timeZone: TimeZone.current.identifier,
            unitSystem: Locale.current.measurementSystem == .metric ? .metric : .us,
            evaluationTime: Date()
        )

        // The citation contract rides behind any caller-provided system prompt
        // so the model knows what the [n] markers in tool results mean.
        let systemPrefixCount = messages.prefix(while: { $0.role == "system" }).count
        messages.insert(OllamaChatMessage(role: "system", content: Self.citationContract), at: systemPrefixCount)

        for turn in 0..<maxLoopTurns {
            guard !Task.isCancelled else { return }

            var tools: [[String: Any]] = []
            if turn < maxLoopTurns - 1 {
                if searchCount < maxSearches { tools.append(webSearchTool) }
                if fetchCount < maxFetches { tools.append(fetchPageTool) }
                if noteCount < maxNotes { tools.append(scratchpadTool) }
                if !structuredResources.isEmpty, projectionCount < maxProjections {
                    tools.append(projectDataTool)
                    tools.append(inspectFieldsTool)
                    tools.append(searchFieldsTool)
                }
            }

            let (toolCalls, thinking) = try await callOllama(
                baseURL: baseURL,
                modelName: modelName,
                messages: messages,
                tools: tools,
                continuation: continuation
            )

            guard !toolCalls.isEmpty else { return }

            var assistantMsg = OllamaChatMessage(role: "assistant", content: "")
            assistantMsg.toolCalls = toolCalls
            if let thinking { assistantMsg.thinking = thinking }
            messages.append(assistantMsg)

            // Plan serially (budget assignment), then execute in parallel.
            var plans: [PlannedToolCall] = []
            var plannedSearches = 0
            var plannedFetches = 0
            var plannedProjections = 0
            var plannedNotes = 0

            for call in toolCalls {
                let action = planAction(
                    for: call,
                    searchesLeft: maxSearches - searchCount - plannedSearches,
                    fetchesLeft: maxFetches - fetchCount - plannedFetches,
                    projectionsLeft: maxProjections - projectionCount - plannedProjections,
                    notesLeft: maxNotes - noteCount - plannedNotes,
                    structuredResources: structuredResources
                )
                if case .note = action { plannedNotes += 1 }
                if case .search(let query, _, _) = action {
                    plannedSearches += 1
                    continuation.yield(.searchStarted(query: query))
                }
                if case .fetch(let url, _) = action {
                    plannedFetches += 1
                    if let domain = Self.displayDomain(of: url) {
                        continuation.yield(.domainsFound([domain]))
                    }
                }
                if case .rmatp = action { plannedProjections += 1 }
                plans.append(PlannedToolCall(call: call, action: action))
            }

            var outcomes = [ToolOutcome?](repeating: nil, count: plans.count)
            // Scratchpad writes are applied below, in call order, on this
            // task: they mutate turn-local state, and two appends racing
            // inside the group would interleave the model's own notes.
            for (index, plan) in plans.enumerated() {
                guard case .note(let text, let replace) = plan.action else { continue }
                noteCount += 1
                scratchpad = Self.applyNote(text, to: scratchpad, replace: replace)
                outcomes[index] = ToolOutcome(
                    content: Self.scratchpadReceipt(scratchpad, writesLeft: maxNotes - noteCount),
                    domains: []
                )
            }
            await withTaskGroup(of: (Int, ToolOutcome).self) { group in
                for (index, plan) in plans.enumerated() {
                    if case .note = plan.action { continue }
                    group.addTask {
                        (index, await self.execute(plan.action, registry: registry, context: turnContext))
                    }
                }
                for await (index, outcome) in group {
                    if !outcome.domains.isEmpty {
                        continuation.yield(.domainsFound(outcome.domains))
                    }
                    if !outcome.sources.isEmpty {
                        continuation.yield(.sourcesFound(outcome.sources))
                    }
                    outcomes[index] = outcome
                }
            }

            searchCount += plannedSearches
            fetchCount += plannedFetches
            projectionCount += plannedProjections

            for outcome in outcomes.compactMap({ $0 }) {
                for resource in outcome.structuredResources where !structuredResources.contains(resource) {
                    structuredResources.append(resource)
                }
            }

            for (plan, outcome) in zip(plans, outcomes) {
                guard let outcome else { continue }
                if outcome.refundSearch { searchCount -= 1 }
                if outcome.refundFetch { fetchCount -= 1 }

                var content = outcome.content
                if case .search = plan.action, (1...2).contains(maxSearches - searchCount) {
                    content += "\n\n(\(maxSearches - searchCount) web_search calls left this turn.)"
                }

                var toolMsg = OllamaChatMessage(role: "tool", content: content)
                toolMsg.toolCallID = plan.call.id
                messages.append(toolMsg)
            }
        }
    }

    // MARK: - Tool call planning + execution

    private struct PlannedToolCall {
        let call: OllamaToolCall
        let action: PlannedAction
    }

    private enum PlannedAction {
        case search(query: String, category: SearchCategory, recency: SearchTimeRange?)
        /// A write to the turn's scratchpad. Carries no I/O, so it is applied
        /// on the loop's own task rather than in the parallel group.
        case note(text: String, replace: Bool)
        case fetch(url: URL, startIndex: Int)
        /// A read against an already-ingested structured resource: projection,
        /// inspection, or field search.
        case rmatp(RMATPAction)
        case denied(message: String)
    }

    private enum RMATPAction {
        case project(resource: ResourceID, arguments: RMATPObject)
        case inspect(resource: ResourceID, addresses: [Address])
        case search(resource: ResourceID, query: String, collection: Address?, limit: Int)
    }

    private struct ToolOutcome {
        let content: String
        let domains: [String]
        /// Citable sources this tool call surfaced, already registered for
        /// turn-global `[n]` numbers.
        var sources: [WebSource] = []
        var refundSearch = false
        var refundFetch = false
        /// Structured resources this call made addressable, which is what
        /// unlocks the RMATP tools on the next turn.
        var structuredResources: [ResourceID] = []
    }

    private func planAction(
        for call: OllamaToolCall,
        searchesLeft: Int,
        fetchesLeft: Int,
        projectionsLeft: Int,
        notesLeft: Int,
        structuredResources: [ResourceID]
    ) -> PlannedAction {
        switch call.function.name {
        case "web_search":
            guard let query = call.function.arguments["query"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                return .denied(message: "web_search requires a non-empty \"query\" argument.")
            }
            guard searchesLeft > 0 else {
                return .denied(message: "Search limit reached for this turn — answer with the information gathered so far.")
            }
            let category: SearchCategory = switch call.function.arguments["category"]?.lowercased() {
            case "news": .news
            case "academic": .academic
            case "images": .images
            default: .general
            }
            let recency = call.function.arguments["recency"].flatMap { SearchTimeRange(rawValue: $0.lowercased()) }
            do {
                let directed = try SearchEngineCatalog.directedQuery(query, engine: call.function.arguments["engine"]?.lowercased())
                return .search(query: directed, category: category, recency: recency)
            } catch {
                return .denied(message: error.localizedDescription)
            }

        case "scratchpad":
            guard let text = call.function.arguments["notes"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else {
                return .denied(message: "scratchpad requires a non-empty \"notes\" argument.")
            }
            guard notesLeft > 0 else {
                return .denied(message: "Scratchpad write limit reached for this turn — use what you have written and answer.")
            }
            let replace = call.function.arguments["replace"].map { $0.lowercased() == "true" } ?? false
            return .note(text: text, replace: replace)

        case "fetch_page":
            guard let urlString = call.function.arguments["url"],
                  let url = URL(string: urlString),
                  url.scheme == "https" || url.scheme == "http" else {
                return .denied(message: "fetch_page requires a valid http(s) \"url\" argument.")
            }
            guard fetchesLeft > 0 else {
                return .denied(message: "Fetch limit reached for this turn — answer with the information gathered so far.")
            }
            let startIndex = call.function.arguments["start_index"].flatMap { Int($0.components(separatedBy: ".").first ?? $0) } ?? 0
            return .fetch(url: url, startIndex: max(0, startIndex))

        case "project_data", "inspect_fields", "search_fields":
            guard projectionsLeft > 0 else {
                return .denied(message: "Data-read limit reached for this turn — answer with what you have.")
            }
            guard let resource = resolveResource(call: call, known: structuredResources) else {
                let known = structuredResources.map(\.rawValue).joined(separator: ", ")
                return .denied(message: known.isEmpty
                    ? "No structured resource has been fetched yet — use fetch_page on a JSON or CSV URL first."
                    : "Unknown \"resource\". Known structured resources: \(known).")
            }
            return planRMATP(call: call, resource: resource)

        default:
            return .denied(message: "Unknown tool: \(call.function.name)")
        }
    }

    /// A single structured resource is the overwhelmingly common case, so an
    /// omitted `resource` argument resolves to the most recent one rather than
    /// costing a repair turn.
    private func resolveResource(call: OllamaToolCall, known: [ResourceID]) -> ResourceID? {
        if let raw = call.function.arguments["resource"], !raw.isEmpty {
            return known.first { $0.rawValue == raw }
        }
        return known.last
    }

    private func planRMATP(call: OllamaToolCall, resource: ResourceID) -> PlannedAction {
        let arguments = call.function.argumentValues

        switch call.function.name {
        case "project_data":
            // Accept both the flat form and a nested `request` object, since
            // models emit both and the meaning is identical.
            let payload = arguments["request"]?.asObject ?? arguments
            return .rmatp(.project(resource: resource, arguments: payload))

        case "inspect_fields":
            var addresses: [Address] = []
            if case .array(let raw)? = arguments["addresses"] {
                addresses = raw.compactMap(Self.address)
            } else if let single = Self.address(arguments["addresses"] ?? .null) {
                addresses = [single]
            }
            guard !addresses.isEmpty else {
                return .denied(message: "inspect_fields requires an \"addresses\" array of field addresses.")
            }
            return .rmatp(.inspect(resource: resource, addresses: addresses))

        default:
            guard let query = arguments["query"]?.asString?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !query.isEmpty else {
                return .denied(message: "search_fields requires a non-empty \"query\" argument.")
            }
            let collection = Self.address(arguments["withinCollection"] ?? .null)
            let limit = (arguments["limit"]?.asDouble).map { Int($0) } ?? 20
            return .rmatp(.search(resource: resource, query: query, collection: collection, limit: limit))
        }
    }

    private static func address(_ value: RMATPValue) -> Address? {
        switch value {
        case .integer(let integer) where integer > 0: return Address(integer)
        case .double(let double) where double > 0: return Address(double)
        case .string(let text): return UInt64(text)
        default: return nil
        }
    }

    private func execute(
        _ action: PlannedAction,
        registry: CitationRegistry,
        context: PresentationContext
    ) async -> ToolOutcome {
        switch action {
        case .denied(let message):
            return ToolOutcome(content: message, domains: [])
        case .search(let query, let category, let recency):
            return await performSearch(query: query, category: category, recency: recency, registry: registry)
        case .fetch(let url, let startIndex):
            return await performFetch(url: url, startIndex: startIndex, registry: registry, context: context)
        case .rmatp(let action):
            return await performRMATP(action, context: context)
        case .note:
            // Applied serially in the loop, before this group runs, because it
            // mutates turn-local state. Reaching here would mean a note slipped
            // into the parallel path, where appends could interleave.
            assertionFailure("scratchpad writes must be applied on the loop's task")
            return ToolOutcome(content: "Scratchpad unavailable.", domains: [])
        }
    }

    // MARK: - RMATP execution

    private func performRMATP(_ action: RMATPAction, context: PresentationContext) async -> ToolOutcome {
        do {
            switch action {
            case .project(let resource, let arguments):
                let result = try await RMATPRuntime.shared.projectFromToolArguments(
                    arguments, resource: resource, defaultContext: context)
                return ToolOutcome(content: RMATPToolRendering.resultMessage(result), domains: [])

            case .inspect(let resource, let addresses):
                let (entries, errors) = try await RMATPRuntime.shared.inspect(
                    addresses: addresses, resource: resource)
                return ToolOutcome(
                    content: RMATPToolRendering.inspectionMessage(entries: entries, errors: errors),
                    domains: [])

            case .search(let resource, let query, let collection, let limit):
                let entries = try await RMATPRuntime.shared.searchFields(
                    query: query, withinCollection: collection, limit: limit, resource: resource)
                return ToolOutcome(
                    content: RMATPToolRendering.searchMessage(entries: entries, query: query),
                    domains: [])
            }
        } catch {
            // Corrective payloads are the point: the model repairs in one turn
            // from the advertised alternatives the error carries.
            return ToolOutcome(content: RMATPToolRendering.errorMessage(error), domains: [])
        }
    }

    // MARK: - web_search execution

    private func performSearch(query: String, category: SearchCategory, recency: SearchTimeRange?, registry: CitationRegistry) async -> ToolOutcome {
        let cacheKey = "\(query.lowercased())|\(category.rawValue)|\(recency?.rawValue ?? "any")"
        let cached = await searchCache.entry(for: cacheKey)

        let entry: SearchResultCache.Entry
        if let cached {
            entry = cached
        } else {
            var preferences = SearchPreferences.default(engineIDs: searchClient.defaultEngineIDs)
            preferences.category = category
            preferences.timeRange = recency

            let response: SearchResponse
            do {
                response = try await searchClient.search(rawQuery: query, preferences: preferences)
            } catch {
                return ToolOutcome(content: "Search failed: \(error.localizedDescription). Preserve the user's source restrictions when retrying.", domains: [])
            }
            let realResults = response.results.filter { !$0.isGeneratedSearchLink }

            // Speculatively warm the page cache with the top fetchable hits — a
            // follow-up fetch_page usually returns instantly.
            let prefetchURLs = realResults
                .filter { !$0.isIndexOnlyLink }
                .compactMap(\.url)
                .filter(PageReader.isFetchable)
            await pageReader.prefetch(Array(prefetchURLs.prefix(2)))

            entry = Self.makeEntry(from: response, realResults: realResults)
            // Do not pin transient engine failures as empty results for five minutes.
            if !entry.answers.isEmpty || !entry.results.isEmpty || entry.diagnostics.isEmpty {
                await searchCache.store(entry, for: cacheKey)
            }
        }

        let (content, sources) = await Self.render(entry, query: query, registry: registry)
        return ToolOutcome(content: content, domains: entry.domains, sources: sources, refundSearch: cached != nil)
    }

    // MARK: - fetch_page execution

    private func performFetch(
        url: URL,
        startIndex: Int,
        registry: CitationRegistry,
        context: PresentationContext
    ) async -> ToolOutcome {
        do {
            let (page, wasCached) = try await pageReader.page(for: url)
            let domains = Self.displayDomain(of: page.finalURL).map { [$0] } ?? []
            // Reuses the search result's number (and title) when the model is
            // reading a result it already saw; a directly-fetched URL gets a
            // fresh number with its domain as the display title.
            let fallbackTitle = Self.displayDomain(of: url) ?? url.absoluteString
            let source = await registry.register(urlString: url.absoluteString, title: fallbackTitle)
            let citation = "Source [\(source.number)] \(url.absoluteString)\n\n"

            // Structured payloads become a manifest, not context. The model
            // reads the field index and then asks for exactly the fields it
            // wants — the payload itself never enters the conversation.
            if let structured = page.structured {
                do {
                    let ingested = try await RMATPRuntime.shared.ingest(
                        data: structured.data,
                        kind: structured.kind,
                        bindingKey: .http(for: page.finalURL),
                        sourceURL: page.finalURL,
                        presentationContext: context,
                        fetchedAt: page.fetchedAt
                    )
                    return ToolOutcome(
                        content: citation + RMATPToolRendering.manifestMessage(
                            ingested.manifest, sourceURL: page.finalURL),
                        domains: domains,
                        sources: [source],
                        refundFetch: wasCached,
                        structuredResources: [ingested.resource]
                    )
                } catch {
                    // Malformed JSON is not a reason to lose the fetch: fall
                    // back to the windowed text path and say why.
                    let note = "[Structured decoding failed: \(error.localizedDescription) — showing raw text.]\n\n"
                    return ToolOutcome(
                        content: citation + note + window(page.text, from: startIndex),
                        domains: domains,
                        sources: [source],
                        refundFetch: wasCached
                    )
                }
            }

            return ToolOutcome(
                content: citation + window(page.text, from: startIndex),
                domains: domains,
                sources: [source],
                refundFetch: wasCached
            )
        } catch let error as PageReader.PageError {
            // Pre-network rejections don't consume the fetch budget.
            let isFree: Bool
            switch error {
            case .newsIndexLink, .unsupportedContentType, .invalidOptions, .emptyQuery, .noSearchEngines: isFree = true
            case .httpStatus, .emptyContent, .accessChallenge, .deadlineExceeded, .downloadLimitExceeded, .invalidNotModifiedResponse: isFree = false
            }
            return ToolOutcome(
                content: "Failed to fetch \(url.absoluteString): \(error.localizedDescription)",
                domains: [],
                refundFetch: isFree
            )
        } catch {
            return ToolOutcome(
                content: "Failed to fetch \(url.absoluteString): \(error.localizedDescription)",
                domains: []
            )
        }
    }

    /// Slices a `fetchWindowLength` window out of the extraction, breaking on
    /// a paragraph boundary, with continuation hints so the model can page
    /// through long documents via `start_index`.
    private func window(_ text: String, from startIndex: Int) -> String {
        let total = text.count
        guard startIndex < total else {
            return "start_index \(startIndex) is past the end of the document (\(total) characters)."
        }

        let start = text.index(text.startIndex, offsetBy: startIndex)
        var body = String(text[start...].prefix(fetchWindowLength))
        var end = startIndex + body.count

        if end < total {
            // Break on the last paragraph boundary so the window ends cleanly.
            if let lastParagraph = body.range(of: "\n\n", options: .backwards)?.upperBound,
               body.distance(from: body.startIndex, to: lastParagraph) > fetchWindowLength / 2 {
                body = String(body[..<lastParagraph])
                end = startIndex + body.count
            }
        }

        var parts: [String] = []
        if startIndex > 0 {
            parts.append("[Continuing from character \(startIndex) of \(total).]\n")
        }
        parts.append(body)
        if end < total {
            parts.append("\n\n[Truncated at character \(end) of \(total) — call fetch_page again with start_index=\(end) to continue reading. Continuations are free.]")
        }
        return parts.joined()
    }

    // MARK: - Result formatting

    /// Snapshots a `SearchResponse` into the cacheable shape `render` consumes.
    /// Citation numbers are deliberately absent — they're per-turn, so cached
    /// entries renumber against the active turn's registry instead of baking
    /// stale numbers into cached text.
    private static func makeEntry(from response: SearchResponse?, realResults: [SearchResult]) -> SearchResultCache.Entry {
        guard let response else {
            return SearchResultCache.Entry(answers: [], results: [], suggestions: [], diagnostics: [], domains: [], createdAt: Date())
        }

        var domains: [String] = []
        for result in realResults {
            if let domain = result.publisherDomain ?? result.url.flatMap(displayDomain), !domains.contains(domain) {
                domains.append(domain)
            }
        }

        let answers = response.answers.prefix(2).map {
            SearchResultCache.Entry.Answer(title: $0.title, body: $0.body, urlString: $0.url?.absoluteString)
        }

        let results = realResults.prefix(8).map { result -> SearchResultCache.Entry.Result in
            var attribution: [String] = []
            if !result.metadata.isEmpty, result.metadata != result.hostDisplay {
                attribution.append(result.metadata)
            }
            attribution.append(result.hostDisplay)
            if let publishedAt = result.publishedAt {
                attribution.append(relativeAge(of: publishedAt))
            }
            return SearchResultCache.Entry.Result(
                title: result.title,
                attribution: attribution.joined(separator: " · "),
                urlString: result.isIndexOnlyLink ? nil : result.url?.absoluteString,
                snippet: result.snippet
            )
        }

        return SearchResultCache.Entry(
            answers: Array(answers),
            results: Array(results),
            suggestions: response.suggestions.prefix(3).map(\.value),
            diagnostics: response.diagnostics,
            domains: domains,
            createdAt: Date()
        )
    }

    /// Renders an entry into the compact text block for the LLM tool result,
    /// registering every citable URL for a turn-global `[n]` number as it goes.
    /// Answers (instant-answer abstracts) are listed first; ranked real-content
    /// results follow with dates and publishers where known.
    static func render(
        _ entry: SearchResultCache.Entry,
        query: String,
        registry: CitationRegistry
    ) async -> (content: String, sources: [WebSource]) {
        var sections: [String] = []
        var sources: [WebSource] = []
        var hasIndexOnly = false

        for answer in entry.answers {
            var lines: [String]
            if let urlString = answer.urlString {
                let source = await registry.register(urlString: urlString, title: answer.title)
                sources.append(source)
                lines = ["[\(source.number)] **\(answer.title)**", answer.body, urlString]
            } else {
                lines = ["**\(answer.title)**", answer.body]
            }
            sections.append(lines.joined(separator: "\n"))
        }

        for result in entry.results {
            let titleSuffix = result.attribution.isEmpty ? "" : " (\(result.attribution))"
            var lines: [String]
            if let urlString = result.urlString {
                let source = await registry.register(urlString: urlString, title: result.title)
                sources.append(source)
                lines = ["[\(source.number)] \(result.title)\(titleSuffix)", urlString]
            } else {
                hasIndexOnly = true
                lines = ["\(result.title)\(titleSuffix)",
                         "(headline index — no direct URL; web_search the headline to read the article)"]
            }
            if !result.snippet.isEmpty {
                lines.append(result.snippet)
            }
            sections.append(lines.joined(separator: "\n"))
        }

        if sections.isEmpty {
            var lines = ["No results found for \"\(query)\"."]
            if !entry.diagnostics.isEmpty {
                lines.append("Engine diagnostics: " + entry.diagnostics.joined(separator: "; "))
            }
            lines.append("Retry a shorter query while preserving the user's source restrictions. Do not substitute unrelated sites or infer facts from an empty result.")
            return (lines.joined(separator: "\n"), [])
        }

        if !entry.diagnostics.isEmpty {
            sections.append("Search coverage warnings: " + entry.diagnostics.joined(separator: "; ") + ". Results from other engines do not establish coverage of a failed engine or the requested site.")
        }

        if hasIndexOnly {
            sections.append("Note: headline-index entries carry publisher and date but no fetchable URL.")
        }

        if !entry.suggestions.isEmpty {
            sections.append("Related searches: " + entry.suggestions.joined(separator: ", "))
        }

        return (sections.joined(separator: "\n\n"), sources)
    }

    private static func relativeAge(of date: Date) -> String {
        let age = max(0, Date().timeIntervalSince(date))
        switch age {
        case ..<3_600: return "\(max(1, Int(age / 60)))m ago"
        case ..<86_400: return "\(Int(age / 3_600))h ago"
        case ..<(30 * 86_400): return "\(Int(age / 86_400))d ago"
        default:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "MMM yyyy"
            return formatter.string(from: date)
        }
    }

    private static func displayDomain(of url: URL) -> String? {
        guard let host = url.host else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: - Single Ollama /api/chat call

    /// Streams one call to Ollama. Text deltas are yielded immediately; the function
    /// returns any tool_calls the model emitted plus the thinking text (if any).
    private func callOllama(
        baseURL: URL,
        modelName: String,
        messages: [OllamaChatMessage],
        tools: [[String: Any]],
        continuation: AsyncThrowingStream<OllamaSearchEvent, Error>.Continuation
    ) async throws -> (toolCalls: [OllamaToolCall], thinking: String?) {
        var body: [String: Any] = [
            "model": modelName,
            "messages": messages.map(\.jsonObject),
            "stream": true,
            "options": ["temperature": 0]
        ]
        if !tools.isEmpty {
            body["tools"] = tools
        }

        var req = URLRequest(url: baseURL.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await session.bytes(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }

        var accumulatedToolCalls: [OllamaToolCall] = []
        var accumulatedThinking: String = ""

        for try await line in bytes.lines {
            guard !Task.isCancelled else { break }
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let msg = obj["message"] as? [String: Any]
            else { continue }

            // Collect thinking tokens (Gemma4 emits <think> reasoning separately).
            if let thinking = msg["thinking"] as? String, !thinking.isEmpty {
                accumulatedThinking += thinking
            }

            // Stream text content deltas.
            if let content = msg["content"] as? String, !content.isEmpty {
                continuation.yield(.textDelta(content))
            }

            // Collect tool calls (arrive on a single line, not streamed token-by-token).
            if let rawCalls = msg["tool_calls"] as? [[String: Any]] {
                // Re-parse the line with the order-preserving codec: a
                // projection request's `fields` is an ordered object, and the
                // output column order is the model's choice. JSONSerialization
                // would drop that ordering on the floor.
                let ordered = (try? RMATPJSON.parse(data))?
                    .asObject?["message"]?.asObject?["tool_calls"]?.asArray

                for (index, raw) in rawCalls.enumerated() {
                    let orderedCall = ordered.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                    if let call = OllamaToolCall(json: raw, ordered: orderedCall) {
                        accumulatedToolCalls.append(call)
                    }
                }
            }
        }

        let thinking = accumulatedThinking.isEmpty ? nil : accumulatedThinking
        return (accumulatedToolCalls, thinking)
    }

    // MARK: - Tool definitions

    /// "Now" for tool descriptions. The schema is rebuilt for every turn, so
    /// this is current at the moment the model reads it — the whole point,
    /// since a model with no stated date silently substitutes its training
    /// cutoff and then searches for the wrong year.
    static func currentMomentDescription(_ now: Date = Date()) -> String {
        let human = now.formatted(
            .dateTime
                .weekday(.wide)
                .month(.wide).day().year()
                .hour().minute()
                .timeZone(.specificName(.short))
        )
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return "\(human) (\(formatter.string(from: now)))"
    }

    private var webSearchTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "web_search",
                "description": "Search the web for current information, news, or facts that may have changed since your training cutoff. Returns titles, URLs, snippets, and dates from multiple sources. Use fetch_page to read a result in full. Today is \(Self.currentMomentDescription()) — search relative to that date, not to your training cutoff: resolve \"today\", \"this week\", \"latest\", and similar to it, set \"recency\" from it, and treat a result dated well before it as possibly stale.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": [
                            "type": "string",
                            "description": "A concise, specific search query — no filler words."
                        ],
                        "engine": [
                            "type": "string",
                            "enum": SearchEngineCatalog.toolChoices,
                            "description": "Choose a provider directly; auto aggregates engines in the category. reddit searches actual Reddit posts (use r/LocalLLaMA to scope); github searches public repositories, not code; mastodon accepts one hashtag on mastodon.social, not full-text; openverse finds openly licensed images. Google/Yahoo may be blocked or require JavaScript: if unavailable choose another engine while preserving source restrictions. Alternatively put bangs in query: !g Google, !b Bing, !y Yahoo, !r Reddit, !m Mastodon, !gh GitHub, !ov Openverse, !ddgw DuckDuckGo, !ddg instant answers, !w Wikipedia, !hn Hacker News, !se Stack Overflow, !gn Google News, !ax arXiv. Use engine OR bangs. Explicit selection overrides category."
                        ],
                        "category": [
                            "type": "string",
                            "enum": ["general", "news", "academic", "images"],
                            "description": "Optional. Use \"news\" for current events (adds dated headlines), \"academic\" for scholarly topics (adds arXiv papers), images for openly licensed images. Defaults to \"general\"."
                        ],
                        "recency": [
                            "type": "string",
                            "enum": ["day", "week", "month", "year"],
                            "description": "Optional discovery window. Some engines cannot enforce it and return a warning; verify source dates. GitHub filters repository push dates, not publication dates."
                        ]
                    ],
                    "required": ["query"]
                ]
            ]
        ]
    }

    /// A place to think between tool calls. The model's own reasoning is not
    /// carried across turns of this loop — only tool results are — so without
    /// somewhere to put them, findings from search #1 have to be re-derived
    /// from raw results when the answer is finally written.
    private var scratchpadTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "scratchpad",
                "description": "Your private notes for this turn. Use it between searches to record what you found, which sources ([n] numbers) support which claim, what is still missing, and how you intend to structure the answer. Appends by default and returns the full contents. Nothing here is shown to the user — write the actual answer as your normal reply, not here.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "notes": [
                            "type": "string",
                            "description": "Text to add. Findings, an outline, open questions — whatever you would otherwise have to re-derive from raw results later."
                        ],
                        "replace": [
                            "type": "boolean",
                            "description": "Optional. True to replace the scratchpad with this text instead of appending — use when reorganising a draft rather than adding to it."
                        ]
                    ],
                    "required": ["notes"]
                ]
            ]
        ]
    }

    /// Scratchpad size cap. Generous enough for an outline over several
    /// searches, small enough that it can't crowd out the search results it
    /// exists to summarise.
    private static let maxScratchpadCharacters = 6000

    private static func applyNote(_ text: String, to scratchpad: String, replace: Bool) -> String {
        let combined = replace || scratchpad.isEmpty ? text : scratchpad + "\n" + text
        guard combined.count > maxScratchpadCharacters else { return combined }
        // Keep the newest material: the tail is where the current draft and
        // the most recent findings are.
        let kept = String(combined.suffix(maxScratchpadCharacters))
        return "[earlier notes dropped — scratchpad full]\n" + kept
    }

    private static func scratchpadReceipt(_ scratchpad: String, writesLeft: Int) -> String {
        var receipt = "Scratchpad now reads:\n\n\(scratchpad)"
        if (0...2).contains(writesLeft) {
            receipt += writesLeft == 0
                ? "\n\n(No scratchpad writes left this turn.)"
                : "\n\n(\(writesLeft) scratchpad writes left this turn.)"
        }
        return receipt
    }

    private var fetchPageTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "fetch_page",
                "description": "Fetch a URL and extract its full readable content as Markdown (HTML pages, plain text, and PDFs). Long documents are windowed — the result tells you the start_index to pass to continue reading, and continuation calls are free.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "url": [
                            "type": "string",
                            "description": "The full https:// URL to fetch."
                        ],
                        "start_index": [
                            "type": "integer",
                            "description": "Optional character offset to continue reading a long document from. Use the value suggested by a previous truncated fetch."
                        ]
                    ],
                    "required": ["url"]
                ]
            ]
        ]
    }

    // MARK: - RMATP tool definitions

    /// The projection request of §10. Every field the model can name here is
    /// drawn from the manifest it was just shown — addresses, formats, units,
    /// and operations all come from advertised sets, so a malformed request is
    /// rejected with alternatives rather than executed against the wrong field.
    private var projectDataTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "project_data",
                "description": "Read rows from a structured resource you fetched, by field address. Select fields, filter, sort, window, and aggregate. Formatting, unit conversion, and time zones are done for you — never compute them yourself.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "resource": [
                            "type": "string",
                            "description": "The resource id from the manifest. Omit if only one resource has been fetched."
                        ],
                        "collection": [
                            "type": "integer",
                            "description": "Address of the collection to read rows from, as listed in the manifest. Omit to read the document's top-level fields as a single row."
                        ],
                        "fields": [
                            "type": "object",
                            "description": "Output name to field. Either an address (\"temp\": 21) or an object: {\"address\": 21, \"unit\": \"celsius\", \"format\": \"number.integer\"} or {\"address\": 27, \"rendering\": {\"visual\": \"direction.abbreviated\", \"spoken\": \"direction.full\"}}. Use only formats and units the manifest advertises for that field."
                        ],
                        "filter": [
                            "type": "object",
                            "description": "Boolean structure is explicit: {\"all\": [...]}, {\"any\": [...]}, {\"not\": {...}}. Leaves are {\"operation\": \"greaterThan\", \"field\": 21, \"value\": 70}. Use atOrAfterEvaluationTime / beforeEvaluationTime for \"from now on\" — never compute times yourself."
                        ],
                        "sort": [
                            "type": "array",
                            "description": "Up to 3 keys: [{\"field\": 21, \"direction\": \"descending\"}]. Sorting happens after filtering and before windowing.",
                            "items": ["type": "object"]
                        ],
                        "window": [
                            "type": "object",
                            "description": "Row window: {\"offset\": 0, \"count\": 12}, or {\"first\": n} / {\"last\": n}."
                        ],
                        "derive": [
                            "type": "array",
                            "description": "Row-local computed fields: [{\"id\": \"spread\", \"operation\": \"subtract\", \"left\": 21, \"right\": 22}]. Reference them by id in fields, filter, and sort.",
                            "items": ["type": "object"]
                        ],
                        "aggregate": [
                            "type": "object",
                            "description": "Scalars alongside the rows: {\"scope\": \"filtered\", \"values\": {\"low\": {\"operation\": \"min\", \"field\": 21}}}. scope is collection (all rows), filtered (default, rows matching the filter), or windowed (only rows returned)."
                        ]
                    ],
                    "required": ["fields"]
                ]
            ]
        ]
    }

    private var inspectFieldsTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "inspect_fields",
                "description": "Get full metadata and value distributions (ranges, distinct counts, null counts, sample values) for specific field addresses. Use before charting to learn a field's cardinality or how often it is null.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "addresses": [
                            "type": "array",
                            "description": "Field addresses to describe.",
                            "items": ["type": "integer"]
                        ],
                        "resource": [
                            "type": "string",
                            "description": "The resource id. Omit if only one resource has been fetched."
                        ]
                    ],
                    "required": ["addresses"]
                ]
            ]
        ]
    }

    private var searchFieldsTool: [String: Any] {
        [
            "type": "function",
            "function": [
                "name": "search_fields",
                "description": "Find fields by name in a wide resource. Matching is substring and token-prefix over field names and paths.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": [
                            "type": "string",
                            "description": "Name fragment to look for, e.g. \"temperature\"."
                        ],
                        "withinCollection": [
                            "type": "integer",
                            "description": "Optional collection address to restrict the search to."
                        ],
                        "limit": [
                            "type": "integer",
                            "description": "Maximum matches to return. Defaults to 20."
                        ],
                        "resource": [
                            "type": "string",
                            "description": "The resource id. Omit if only one resource has been fetched."
                        ]
                    ],
                    "required": ["query"]
                ]
            ]
        ]
    }
}

// MARK: - Citation registry

/// Assigns turn-global citation numbers to source URLs. The same URL always
/// maps to the same number (and keeps its first-seen title), so `[n]` means
/// one thing across every tool result in the turn — searches, cache hits, and
/// fetches alike.
actor CitationRegistry {
    private var byURL: [String: WebSource] = [:]
    private var nextNumber = 1

    func register(urlString: String, title: String) -> WebSource {
        if let existing = byURL[urlString] { return existing }
        let source = WebSource(number: nextNumber, title: title, urlString: urlString)
        nextNumber += 1
        byURL[urlString] = source
        return source
    }
}

// MARK: - Search result cache

/// Session-scoped cache of *structured* search results. Repeated identical
/// searches (common when a model retries or re-plans) are answered instantly
/// and refunded to the turn's search budget. Entries carry no citation
/// numbers — those are assigned per turn when an entry is rendered.
actor SearchResultCache {
    struct Entry: Sendable {
        struct Answer: Sendable {
            let title: String
            let body: String
            let urlString: String?
        }
        struct Result: Sendable {
            let title: String
            /// Pre-joined "metadata · host · age" display string.
            let attribution: String
            /// nil when the result has no directly fetchable URL (headline index).
            let urlString: String?
            let snippet: String
        }

        let answers: [Answer]
        let results: [Result]
        let suggestions: [String]
        let diagnostics: [String]
        let domains: [String]
        let createdAt: Date
    }

    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 5 * 60
    private let maxEntries = 16

    func entry(for key: String) -> Entry? {
        guard let entry = entries[key], Date().timeIntervalSince(entry.createdAt) < ttl else { return nil }
        return entry
    }

    func store(_ entry: Entry, for key: String) {
        entries[key] = entry
        if entries.count > maxEntries,
           let oldest = entries.min(by: { $0.value.createdAt < $1.value.createdAt }) {
            entries.removeValue(forKey: oldest.key)
        }
    }
}

// MARK: - Message types

public struct OllamaChatMessage: Sendable {
    var role: String
    var content: String
    var images: [String]?
    var toolCalls: [OllamaToolCall]?
    var toolCallID: String?
    var thinking: String?

    public init(role: String, content: String, images: [String]? = nil) {
        self.role = role
        self.content = content
        self.images = images
    }

    var jsonObject: [String: Any] {
        var d: [String: Any] = ["role": role, "content": content]
        if let images, !images.isEmpty  { d["images"] = images }
        if let toolCallID { d["tool_call_id"] = toolCallID }
        if let thinking, !thinking.isEmpty { d["thinking"] = thinking }
        if let toolCalls, !toolCalls.isEmpty {
            d["tool_calls"] = toolCalls.map { call -> [String: Any] in
                // Echo the structured arguments, so a projection request in the
                // transcript still reads as the object the model actually sent.
                let arguments = RMATPValue.object(call.function.argumentValues).foundationObject
                var f: [String: Any] = ["name": call.function.name, "arguments": arguments]
                if let idx = call.function.index { f["index"] = idx }
                var tc: [String: Any] = ["function": f]
                if let id = call.id { tc["id"] = id }
                return tc
            }
        }
        return d
    }
}

struct OllamaToolCall: Sendable {
    let id: String?
    struct Function: Sendable {
        let name: String
        /// Flat string view, which is all the search and fetch tools need.
        let arguments: [String: String]
        /// Structure-preserving view. A projection request is a nested object,
        /// so stringifying it would make it unparseable.
        let argumentValues: RMATPObject
        let index: Int?
    }
    let function: Function

    init?(json: [String: Any], ordered: RMATPValue? = nil) {
        guard let fnRaw = json["function"] as? [String: Any],
              let name = fnRaw["name"] as? String
        else { return nil }

        let argsRaw = fnRaw["arguments"]

        // Prefer the order-preserving parse of the same tool call; fall back to
        // the Foundation object when it isn't available.
        var values = ordered?.asObject?["function"]?.asObject?["arguments"]?.asObject
        if values == nil {
            if let argsDict = argsRaw as? [String: Any], case .object(let object) = RMATPValue(argsDict) {
                values = object
            } else if let argsStr = argsRaw as? String,
                      case .object(let object)? = try? RMATPJSON.parse(argsStr) {
                // Some models emit the whole argument object as a JSON string.
                values = object
            }
        }
        let argumentValues = values ?? RMATPObject()

        // Scalars stringify for the legacy accessor; nested values are left to
        // `argumentValues` rather than being flattened into unusable text.
        var args: [String: String] = [:]
        for (key, value) in argumentValues.entries {
            if let scalar = value.scalarDescription { args[key] = scalar }
        }

        self.id = json["id"] as? String
        self.function = Function(
            name: name,
            arguments: args,
            argumentValues: argumentValues,
            index: fnRaw["index"] as? Int
        )
    }
}

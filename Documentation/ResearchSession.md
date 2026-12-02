# ResearchSession and typed documents

Available in WebResearch 0.2.0. Existing `BrowserSearch`, `PageFetch`, `PageSession`, and Ollama entry points remain source compatible. Core has no YouTubeKit dependency.

## Search and read without a model

```swift
import Foundation
import WebResearch

let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("MyApp-WebResearch")
let options = ResearchOptions(
    requestTimeout: 10,
    operationTimeout: 60,
    maximumConcurrentRequests: 4,
    maximumRequestsPerHost: 2,
    diskCacheDirectory: cache,
    cacheNamespace: "public-en"
)
let research = ResearchSession(options: options)
let report = try await research.research(
    "Swift concurrency", engines: [.web, .wikipedia, .github], maximumSources: 3
)
for source in report.sources {
    if let document = source.document {
        print(document.title ?? document.url.absoluteString)
        print(document.body)
        for citation in document.citations.prefix(3) {
            print(citation.id, citation.quote, citation.sourceURL)
        }
    } else if let failure = source.failure {
        print(source.url, failure.code, failure.message)
    }
}
```

`search` merges tracker-cleaned duplicate URLs, combines their source names, and ranks them using reciprocal ranks from the selected engines. Result order is deterministic for the same provider responses. Provider errors remain in `diagnostics`. Existing single-engine search is still available; `BrowserSearch.search(_:engines:limit:session:options:)` exposes aggregation directly.

`fetch(_:)` returns a `ResearchDocument`. `fetchAll(_:)` preserves the input URL order and returns a success or typed failure for each URL. `research` searches first and fetches the highest-ranked selected results. Cancellation and an overall deadline throw instead of returning an apparently complete report. Individual HTTP/extraction failures do not discard other successful sources.

Apps can supply `ResearchSearchProvider` and `HTTPTransport` implementations. Native search and page requests share the session's concurrency budget. The per-host scheduler uses the issued request/engine host; URLSession manages HTTP redirect hops within that request. Separate `ResearchSession` instances have independent budgets.

## Typed extraction

```swift
let page = try await PageFetch.fetch(URL(string: "https://www.swift.org/documentation/")!)
print(page.text)                 // Existing front-matter + Markdown representation.
print(page.document.body)        // Extracted body, without front matter.
print(page.document.title as Any)
print(page.document.author as Any)
print(page.document.publishedAt as Any)
print(page.document.kind)
print(page.document.extractor)
print(page.document.warnings)
```

A document retains requested and final URLs, title, author, raw publication date, parsed publication date when an ISO timestamp is available, description, kind, feed URL, extractor provenance, warnings, fetch time, HTTP validators and validation time, a content hash, and citations. Date-only or ambiguous publication strings remain in `published` without inventing a timezone.

`ResearchDocument`, `ResearchCitation`, search results, options, batch outcomes, and research reports are Codable. The SHA-256 content hash identifies the exact extracted body. A document ID combines its final URL and content hash; a citation ID combines that snapshot ID and text range. Revalidation of unchanged content preserves IDs.

## Quotations and locators

```swift
if let citation = document.citation(for: "an exact passage from document.body") {
    print(citation.quote)
    print(citation.sourceURL)
    print(citation.location.headingPath)
    print(citation.location.pageNumber as Any)
    print(citation.location.startTime as Any)
    let range = citation.location.range // UTF-16 offsets into document.body.
    print(range.lowerBound, range.upperBound)
}
```

Quotations are literal and case sensitive. The optional `occurrence` argument selects a repeated passage. Missing text returns nil. Offsets refer to the stored Markdown/text snapshot, not raw HTML or a model-generated summary. Automatically generated citation units are paragraphs; custom quotations can select any exact supported passage.

HTML/DocC citations retain heading paths and link to real source anchors when available. PDF citations retain one-based page numbers and `#page=N` links; quotations spanning pages include `endPageNumber`. Caption citations retain segment start/end times and timestamp links. Transcripts can represent spoken text without claiming to describe visual content. Truncation notices are excluded from supporting evidence.

## Budgets and cancellation

| Option | Default | Meaning |
|---|---:|---|
| `requestTimeout` | 12 seconds | Upper bound for a request/provider operation, including waiting for a slot |
| `operationTimeout` | 30 seconds | Deadline for fetch, search, batch, or the complete research call |
| `maximumDownloadBytes` | 8 MB | HTTP response body limit |
| `maximumHTMLBytes` | 1.5 MB | Input markup processed by extraction |
| `maximumDocumentCharacters` | 1,000,000 | Returned text bound; truncation is reported |
| `maximumConcurrentRequests` | 4 | Shared request/provider slots in a research session |
| `maximumRequestsPerHost` | 2 | Concurrent issued requests to a host |
| `cacheLifetime` | 15 minutes | Maximum local freshness, shortened by server policies |
| `maximumMemoryCacheEntries` | 24 | In-memory entry limit |
| `maximumMemoryCacheBytes` | 64 MB | Conservative text/payload/citation memory-cost budget |
| `maximumDiskCacheBytes` | 64 MB | Budget for managed cache files in the selected directory |
| `diskCacheDirectory` | nil | Extracted-document persistence is opt-in |
| `cacheNamespace` | `default` | Partition for application/language/authentication contexts |
| `executesJavaScript` | true | Enable the bounded native DOM fallback |

Invalid options throw `ResearchError.invalidOptions` before fetching. Standard URLSession downloads enforce byte limits while streaming. Custom transports can implement `BoundedHTTPTransport` for a wire-level bound; otherwise their returned Data is checked after their own download completes. Third-party providers own their internal I/O; core limits their operation, cancels losing work, and discards late results.

Cancelling a Swift task cancels its fetch/search wait. Identical page requests are coalesced; a cancelled waiter does not cancel another live waiter. When no waiters remain, the underlying task is cancelled and cannot populate the cache later. Deadlines return promptly even if a third-party provider ignores cancellation. Such a provider retains its concurrency slot until its work actually finishes.

## Persistent cache and freshness

The cache stores extracted snapshots and citation locations, so a new session can reuse them without parsing again. Entries are atomic, versioned, and bounded by the disk budget. Old managed entries are evicted; unrelated files are left alone. Corrupt or unwritable caches do not prevent reading a page; diagnostics are available through `cacheDiagnostics()`.

Freshness is the minimum of the configured lifetime and server policy. Stale snapshots send `If-None-Match`, or `If-Modified-Since` when no ETag is available. A 304 updates validation time while preserving the original document and citations. A changed representation is extracted as a new snapshot. `Cache-Control: no-store` and `Vary: *` prevent storage; `no-cache` forces validation. Policies from redirect/AMP targets, DocC data, and external rendering resources also constrain composite documents. A shell's validator cannot validate a separate JSON/AMP/redirect representation.

Use different namespaces when transport credentials, locale, or application context change. `clearCache()` clears memory and managed files for that namespace. Disk budgets apply to managed entries in the directory. Foundation's separate HTTP cache is not the extracted-document cache; page transport requests bypass its reads so 304 responses and freshness remain explicit.

Caption providers have an optional `cacheIdentifier`. Nil keeps their documents memory-only, preventing accidental disk reuse across opaque language/configuration changes. Providers that opt in should use a stable identifier for their effective configuration. This is independent of `cacheNamespace`, and both participate in the cache identity.

## Verification

The added tests exercise typed metadata and Unicode quote offsets, linked specification headings, PDF page and transcript-time locators, stable IDs, duplicate search merging, partial failures, shared concurrency, download bounds, noncooperative-provider deadlines, queue cancellation, coalescing, disk reuse, ETag/Last-Modified revalidation, composite freshness, cache namespaces, corruption, byte budgets, and caption configuration isolation. The existing real-site and optional YouTubeKit tests also run against this API.

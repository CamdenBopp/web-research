# WebResearch

A standalone Swift package for searching the web, reading pages, extracting full-text articles and feeds, and running an Ollama research loop.

WebResearch consolidates BrowserKit's native SearXNG-style search, the RSSParse/FiveFilters extraction pipeline and bundled site rules, and the JSToSwift parser used by the lightweight DOM renderer. There are no local path dependencies. SwiftSoup is the only external Swift package dependency.

## Requirements

- Swift 6.0 or later
- macOS 14+, iOS 17+, or visionOS 1+
- Apple SDK frameworks, including PDFKit, and the SDK's libxml2

The package is tested on macOS. iOS and visionOS are declared deployment targets; Linux is not supported by the complete package because page reading uses PDFKit. The extraction and transpiler targets retain their original Swift 5 language mode.

## Install

Add this dependency to your `Package.swift`:

```swift
.package(url: "https://github.com/CamdenBopp/web-research.git", from: "0.1.2")
```

Then add the library to your target:

```swift
.product(name: "WebResearch", package: "web-research")
```

## Search and read

```swift
import Foundation
import WebResearch

let results = try await BrowserSearch.search("Swift concurrency", engine: .web)
for hit in results.hits {
    print(hit.title, hit.url)
}

if let url = results.hits.first?.url {
    let page = try await PageFetch.fetch(url)
    print(page.finalURL)
    print(page.text)
}
```

Search supports DuckDuckGo, Wikipedia, Google News, arXiv, Google, Bing, Yahoo, Reddit, Mastodon hashtags, GitHub repositories, Openverse images, instant answers, Hacker News, and Stack Overflow. These are native clients; a SearXNG server is not required. Provider availability and HTML formats can change. Inspect `results.diagnostics` for provider failures.

Page reading uses site-specific FiveFilters rules, Readability and Defuddle extraction, payload recovery, PDF text extraction, and a bounded JavaScript/DOM fallback. The DOM fallback implements a subset of browser behavior; it is not a full browser. Extracted articles include Markdown and metadata front matter. `PageSession` supports custom HTTP transports and cassette recording/replay.

## Full-text RSS

```swift
import WebResearch

var options = FTROptions()
if let directory = SiteConfigData.directoryURL {
    options.siteConfigDirs = [directory.path]
}
let generator = FullTextFeedGenerator(options: options)
let feed = try await generator.makeFullTextFeed(url: "https://example.com/rss")
```

See [RSSParse documentation](Documentation/RSSParse.md) for extraction options and feed generation. The site rule files are bundled as a SwiftPM resource.

## Ollama research loop

```swift
import Foundation
import WebResearch

let service = OllamaWebSearchService()
let events = service.stream(
    baseURL: URL(string: "http://localhost:11434")!,
    modelName: "your-tool-capable-model",
    messages: [OllamaChatMessage(role: "user", content: "Research Swift concurrency")]
)
for try await event in events {
    print(event)
}
```

This requires a running Ollama server and a model capable of tool calling. The loop searches, fetches, and pages through sources, with citation events and structured JSON/CSV handling through [RMATP](Sources/BrowserKit/RMATP/README.md).

## Products and compatibility

`WebResearch` re-exports the public APIs of `BrowserKit`, `FullTextRSS`, and `SiteConfigData`. Existing code can continue to use the `BrowserKit`, `FullTextRSS`, `HTMLDOM`, `Readability`, `SiteConfigData`, and `JSToSwiftKit` library products directly. Module and type names have been preserved.

```sh
swift test
swift run bkfetch --full https://example.com/article
swift run rssparse --help
swift run jstoswift --help
```

`bkeval` provides a manual extraction scoreboard over bundled site rules. Live engine smoke tests are opt-in with `BROWSERKIT_LIVE_ENGINES=1 swift test --filter AdditionalEngineTests.testLiveProviderSmoke`; the default suite uses fixtures and replay cassettes.

## Website compatibility

The [December 2026 website audit](Documentation/website-audit/2026-12-02.md) documents real-site failures, fixes, and remaining limits. Recovery includes DocC render-node JSON, typed recipe instructions, LaTeXML papers, and semantic landing-page regions. Browser-verification interstitials are reported as errors.

## License and provenance

Original code is MIT licensed. Six FiveFilters-derived extraction files remain AGPL-3.0-only; Readability retains Apache-2.0, and site rules retain CC0. See the file-level [license map](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md). This is a mixed-license project, rather than an option to use the FiveFilters code under MIT. The combined `WebResearch` and `BrowserKit` products link AGPL code and must be distributed in compliance with AGPL; individual MIT files remain available under MIT.

This repository is a separate snapshot of the local packages, consolidated on December 1, 2026. It does not replace or modify those packages. Local benchmark reports and the disposable model evaluation harness are omitted.

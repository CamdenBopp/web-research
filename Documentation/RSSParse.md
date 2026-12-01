# RSSParse — FiveFilters Full-Text RSS, ported to Swift

A Swift port of the [FiveFilters](https://fivefilters.org) Full-Text RSS
codebase (the AGPL free release, v3.8, by Keyvan Minoukadeh): take a partial
RSS/Atom feed — or any article URL — and produce a feed containing the full
extracted article content.

## What was ported

| Original (PHP) | Swift |
|---|---|
| `libraries/content-extractor/SiteConfig.php` | `FullTextRSS/SiteConfig.swift` |
| `libraries/content-extractor/ContentExtractor.php` | `FullTextRSS/ContentExtractor.swift` |
| `libraries/readability/Readability.php` (php-readability, Apache-2.0) | `Readability` module |
| `libraries/feedwriter/` | `FullTextRSS/FeedWriter.swift` |
| `makefulltextfeed.php` (orchestration) | `FullTextRSS/FullTextFeed.swift` |
| `extract.php` | `rssparse extract` subcommand |
| PHP `DOMDocument`/`DOMXPath` (libxml2) | `HTMLDOM` module — Swift wrapper over the same libxml2 |
| SimplePie (third-party, ~30k lines) | compact `FeedParser.swift` (Foundation `XMLParser`) |
| `humble-http-agent/` | `HttpClient.swift` (URLSession, same behaviors) |
| [ftr-site-config](https://github.com/fivefilters/ftr-site-config) rules | `site-config/` (data, unchanged — public domain) |

Deliberately not ported (host-environment concerns, not extraction logic):
the web front-end/admin UI, API keys, Zend/APC caching, proxy support,
htmLawed XSS filtering, html5php serialization (libxml serializes output),
and Text_LanguageDetect (language comes from feed/page metadata only).

## Requirements

- macOS 13+ (Apple silicon or Intel), Swift 5.10+ toolchain
- libxml2 (system-provided; Homebrew's is picked up via pkg-config if present)

## Usage

```bash
swift build -c release

# Full-text feed from a partial feed:
.build/release/rssparse feed https://example.com/rss --max 5 > fulltext.xml

# Single-article extraction as JSON (like extract.php):
.build/release/rssparse extract https://example.com/article

# Options: --links footnotes|remove, --no-images, --summary, --site-config DIR,
#          --use-extracted-title, --exclude-on-fail, --debug, ...
rssparse --help
```

As a library:

```swift
import FullTextRSS

var options = FTROptions()
options.siteConfigDirs = ["site-config"]
let generator = FullTextFeedGenerator(options: options)
let rss = try await generator.makeFullTextFeed(url: "https://example.com/rss")
let article = try await generator.extract(url: "https://example.com/article")
```

Extraction uses the same three-stage strategy as the PHP original:

1. **Site config rules** (`site-config/*.txt`, XPath-based, the shared
   FiveFilters/ftr-site-config ruleset) — title, body, author, date, strip
   rules, single-page and multi-page link handling.
2. **Microformat/metadata autodetection** — hentry, instapaper classes,
   schema.org `articleBody`, OpenGraph/Twitter Card metadata.
3. **Readability fallback** — port of php-readability's content scoring.

## License

Mixed MIT / AGPL-3.0-only (see [license map](../LICENSE)). The six
FiveFilters-derived extraction files remain AGPL-3.0-only as derivatives of Full-Text RSS 3.8,
copyright © Keyvan Minoukadeh / FiveFilters.org. The Readability module
derives from php-readability (Apache-2.0, itself based on Arc90's
readability.js). Site config files are public domain (CC0). This port is not
affiliated with or endorsed by FiveFilters.org.

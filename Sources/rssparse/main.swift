// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import FullTextRSS
import SiteConfigData

// rssparse — Swift port of FiveFilters Full-Text RSS endpoints.
//   feed    <url>  → makefulltextfeed.php (full-text RSS on stdout)
//   extract <url>  → extract.php (article JSON on stdout)

let usage = """
usage: rssparse <command> <url> [options]

commands:
  feed <url>       Generate a full-text RSS feed from a feed (or page) URL
  extract <url>    Extract article content from a page URL, output JSON

options:
  --max <n>              Max feed items to process (default 5, cap 10)
  --links <mode>         preserve | footnotes | remove (default preserve)
  --no-images            Strip images from extracted content
  --accept <mode>        auto | feed | html (default auto)
  --use-extracted-title  Prefer extracted titles over feed item titles
  --use-effective-url    Use post-redirect URLs for item links
  --exclude-on-fail      Drop items whose extraction failed
  --summary              Include excerpt/summary in output
  --no-content           Omit full content from output
  --site-config <dir>    Site config directory (repeatable; searched in order;
                         defaults to ./site-config when present)
  --debug                Verbose extraction logging on stderr
  --output <file>        Write output to file instead of stdout
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args == ["--help"] || args == ["-h"] {
    print(usage)
    exit(0)
}
guard args.count >= 2 else {
    fail(usage)
}

let command = args.removeFirst()
guard ["feed", "extract"].contains(command) else {
    fail("Unknown command: \(command)\n\n\(usage)")
}
let url = args.removeFirst()

var options = FTROptions()
var accept = FullTextFeedGenerator.AcceptMode.auto
var maxItems: Int? = nil
var outputPath: String? = nil

func nextValue(_ flag: String) -> String {
    guard !args.isEmpty else { fail("Missing value for \(flag)") }
    return args.removeFirst()
}

while !args.isEmpty {
    let arg = args.removeFirst()
    switch arg {
    case "--max":
        maxItems = Int(nextValue(arg))
    case "--links":
        guard let mode = FTROptions.LinkHandling(rawValue: nextValue(arg)) else {
            fail("Invalid --links mode")
        }
        options.links = mode
    case "--no-images":
        options.stripImages = true
    case "--accept":
        guard let mode = FullTextFeedGenerator.AcceptMode(rawValue: nextValue(arg)) else {
            fail("Invalid --accept mode")
        }
        accept = mode
    case "--use-extracted-title":
        options.favourFeedTitles = false
    case "--use-effective-url":
        options.favourEffectiveURL = true
    case "--exclude-on-fail":
        options.excludeItemsOnFail = true
    case "--summary":
        options.summary = true
    case "--no-content":
        options.content = false
    case "--site-config":
        options.siteConfigDirs.append(nextValue(arg))
    case "--debug":
        options.debug = true
    case "--output", "-o":
        outputPath = nextValue(arg)
    case "--help", "-h":
        print(usage)
        exit(0)
    default:
        fail("Unknown option: \(arg)\n\n\(usage)")
    }
}

// Default site-config directory: ./site-config if present, else the rules
// bundled in the SiteConfigData resource target.
if options.siteConfigDirs.isEmpty {
    let candidate = FileManager.default.currentDirectoryPath + "/site-config"
    if FileManager.default.fileExists(atPath: candidate) {
        options.siteConfigDirs = [candidate]
    } else if let bundled = SiteConfigData.directoryURL {
        options.siteConfigDirs = [bundled.path]
    }
}

if command == "extract" {
    // extract.php presets: summary enabled.
    options.summary = true
}

let generator = FullTextFeedGenerator(options: options)

func emit(_ text: String) {
    if let outputPath {
        do {
            try text.write(toFile: outputPath, atomically: true, encoding: .utf8)
        } catch {
            fail("Could not write \(outputPath): \(error)")
        }
    } else {
        print(text)
    }
}

do {
    switch command {
    case "feed":
        let rss = try await generator.makeFullTextFeed(url: url, accept: accept, maxItems: maxItems)
        emit(rss)
    case "extract":
        let result = try await generator.extract(url: url)
        var object: [String: Any] = [
            "title": result.title,
            "content": result.content,
            "excerpt": result.excerpt,
            "url": result.url,
            "effective_url": result.effectiveURL,
        ]
        object["author"] = result.author
        object["date"] = result.date
        object["language"] = result.language
        if result.nativeAd { object["native_ad"] = true }
        for (k, v) in result.opengraph { object[k] = v }
        for (k, v) in result.twitterCard { object[k] = v }
        let data = try JSONSerialization.data(withJSONObject: object,
                                              options: [.prettyPrinted, .sortedKeys])
        emit(String(decoding: data, as: UTF8.self))
    default:
        fail(usage)
    }
} catch {
    fail("\(error)")
}

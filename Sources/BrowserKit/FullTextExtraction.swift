// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  FullTextExtraction.swift
//  BrowserKit
//
//  Primary HTML extraction path: the vendored rssparse package (Swift port of
//  FiveFilters Full-Text RSS) — per-site XPath rules from ftr-site-config,
//  then microformat/OpenGraph autodetection, then Arc90 Readability scoring.
//  Returns nil when it can't extract enough, in which case PageReader moves
//  down the chain (payload recovery, then Defuddle).
//

import Foundation
import FullTextRSS
import SiteConfigData

enum FullTextExtraction {
    /// Below this much extracted text we treat the result as a miss and let
    /// the next extractor have a try instead.
    private static let minimumBodyLength = 200

    static func extract(html: String, url: URL) -> ExtractedDocument? {
        // A fresh store per call: SiteConfigStore caches parsed configs and is
        // not thread-safe; per-host .txt parsing is cheap enough not to share.
        let directories = [SiteConfigData.directoryURL?.path].compactMap { $0 }
        let extractor = ContentExtractor(store: SiteConfigStore(directories: directories))
        extractor.stripImages = true // images are skipped in LLM context

        guard extractor.process(html: html, url: url.absoluteString),
              let content = extractor.getContent(),
              let markdown = try? DefuddleMarkdownRenderer.render(html: content.innerHTML, baseURL: url)
        else { return nil }

        let body = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.count >= minimumBodyLength else { return nil }

        let openGraph = extractor.getOpenGraph()
        let authors = extractor.getAuthors()
        return ExtractedDocument(
            title: extractor.getTitle(),
            author: authors.isEmpty ? nil : authors.joined(separator: ", "),
            published: extractor.getDate().map { $0.formatted(.iso8601) },
            description: openGraph["og:description"],
            extractor: "fivefilters",
            body: body
        )
    }
}

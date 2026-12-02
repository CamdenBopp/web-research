// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  ExtractedDocument.swift
//  BrowserKit
//
//  The shared output shape for every HTML extraction path (FiveFilters,
//  payload recovery, Defuddle, feeds). Rendered as Markdown with YAML front
//  matter carrying metadata, provenance, and warnings — one builder so the
//  model sees a single consistent document format regardless of which
//  extractor produced it.
//

import Foundation

struct ExtractedDocument: Sendable {
    var title: String?
    var author: String?
    var published: String?
    var description: String?
    /// What the response *is*: article, feed, text…
    var kind: String = "article"
    /// Which extraction path produced the body (provenance).
    var extractor: String
    /// Feed alternate declared by the page, when one exists — lets the
    /// caller pivot from an index page to structured listings.
    var feedURL: String?
    var warnings: [String] = []
    /// Markdown body, no front matter.
    var body: String

    var headingAnchors: [ExtractedHeadingAnchor] = []
    var citationSpans: [ExtractedCitationSpan] = []
    var evidenceUTF16Limit: Int?

    /// Body too small to plausibly be the document — the trigger for the
    /// AMP retry and the JS-shell warning.
    var isThin: Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).count < 200
    }

    /// Fill metadata holes from a secondary source without overriding what
    /// the primary extractor found.
    mutating func mergeMetadata(title: String? = nil, author: String? = nil,
                                published: String? = nil, description: String? = nil) {
        if self.title?.isEmpty != false, let title, !title.isEmpty { self.title = title }
        if self.author?.isEmpty != false, let author, !author.isEmpty { self.author = author }
        if self.published?.isEmpty != false, let published, !published.isEmpty { self.published = published }
        if self.description?.isEmpty != false, let description, !description.isEmpty { self.description = description }
    }

    /// Front matter + body.
    func rendered(url: URL) -> String {
        var lines: [String] = ["---"]
        func field(_ name: String, _ value: String?) {
            guard let value, !value.isEmpty else { return }
            lines.append("\(name): \(Self.yamlScalar(value))")
        }
        field("title", title)
        field("author", author)
        field("published", published)
        field("description", description)
        field("site", url.host)
        field("url", url.absoluteString)
        field("kind", kind)
        field("extractor", extractor)
        field("feed", feedURL)
        if !warnings.isEmpty {
            lines.append("warnings:")
            for warning in warnings {
                lines.append("  - \(Self.yamlScalar(warning))")
            }
        }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n\n" + body
    }

    /// Double-quoted YAML scalar: safe for colons, quotes, and stray markup;
    /// newlines collapse to spaces (metadata is single-line by contract).
    private static func yamlScalar(_ value: String) -> String {
        let flattened = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .components(separatedBy: .newlines)
            .joined(separator: " ")
        return "\"\(flattened)\""
    }
}

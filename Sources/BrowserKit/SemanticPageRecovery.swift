// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import SwiftSoup

/// Article scoring can select one paragraph or image caption on landing pages.
/// Respect an explicit main region, or return headline links for a card index.
enum SemanticPageRecovery {
    /// ReSpec, Bikeshed, and xml2rfc already mark a complete specification.
    /// Density-based article scoring otherwise often selects acknowledgments.
    static func specification(html: String, url: URL) -> ExtractedDocument? {
        guard html.range(of: "generator", options: .caseInsensitive) != nil,
              let parsed = try? SwiftSoup.parse(html, url.absoluteString),
              let generator = try? parsed.select("meta[name=generator]").first()?.attr("content").lowercased(),
              ["respec", "bikeshed", "xml2rfc"].contains(where: { generator.hasPrefix($0) }),
              let body = parsed.body() else { return nil }
        _ = try? body.select("script, style, nav, footer, svg, iframe, form, .head, #toc, .toc, .dfn-panel, #respec-ui, a.pilcrow").remove()
        guard let markup = try? body.html(),
              let markdown = try? DefuddleMarkdownRenderer.render(html: markup, baseURL: url),
              markdown.count >= 200 else { return nil }
        return ExtractedDocument(title: try? parsed.title(), kind: "specification", extractor: "semantic/specification", body: markdown)
    }

    static func recover(html: String, url: URL, currentBodyLength: Int) -> ExtractedDocument? {
        guard currentBodyLength < 1600,
              let parsed = try? SwiftSoup.parse(html, url.absoluteString) else { return nil }
        let isRoot = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
        let type = try? parsed.select("meta[property=og:type]").first()?.attr("content")
        guard isRoot || type?.lowercased() == "website" else { return nil }
        let minimumLength = max(1000, currentBodyLength * 2)
        let links = isRoot ? (try? parsed.select("article h2 a[href], article h3 a[href]")) : nil
        var seen = Set<String>()
        var lines: [String] = []
        for link in links?.array() ?? [] {
            guard let title = try? link.text(), !title.isEmpty,
                  let href = try? link.attr("href"),
                  let target = URL(string: href, relativeTo: url)?.absoluteURL,
                  ["https", "http"].contains(target.scheme ?? ""),
                  seen.insert(target.absoluteString).inserted else { continue }
            lines.append("- [\(title)](\(target.absoluteString))")
            if lines.count == 25 { break }
        }
        let body = lines.joined(separator: "\n\n")
        if lines.count < 3 || body.count < minimumLength {
            if let main = try? parsed.select("main, [role=main]").first() {
                _ = try? main.select("nav, footer, script, style, svg, iframe, form").remove()
                if let markup = try? main.html(),
                   let body = try? DefuddleMarkdownRenderer.render(html: markup, baseURL: url), body.count >= minimumLength {
                    return ExtractedDocument(title: try? parsed.title(), kind: "page", extractor: "semantic/main", body: body)
                }
            }
            return nil
        }
        var result = ExtractedDocument(title: try? parsed.title(), kind: "listing", extractor: "semantic/headlines", body: body)
        result.warnings.append("This is a headline index, not an article. Fetch a story's link for its full content.")
        return result
    }
}

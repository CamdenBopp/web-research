// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import SwiftSoup

/// DocC publishes a render-node JSON alongside each HTML app shell. Reading
/// that representation avoids executing the documentation site's JS application.
enum DocCRecovery {
    static func dataURL(html: String, pageURL: URL) -> URL? {
        guard pageURL.path.contains("/documentation") || pageURL.path.contains("/tutorials"),
              html.contains("id=\"app\"") || html.contains("id='app'"),
              html.contains("chunk-vendors"), html.contains("index.") else { return nil }
        let parts = pageURL.path.components(separatedBy: "/").filter { !$0.isEmpty }
        guard let start = parts.firstIndex(where: { $0 == "documentation" || $0 == "tutorials" }) else { return nil }
        var components = URLComponents(url: pageURL, resolvingAgainstBaseURL: false)
        var deployment = "/" + parts.prefix(start).joined(separator: "/")
        // Apple serves the app under /tutorials/ while public URLs remain
        // /documentation/… . Other DocC deployments use a versioned prefix.
        if let document = try? SwiftSoup.parse(html, pageURL.absoluteString),
           let base = try? document.select("base[href]").first()?.attr("href"),
           let resolved = URL(string: base, relativeTo: pageURL)?.absoluteURL,
           resolved.host == pageURL.host {
            deployment = resolved.path
        }
        let prefix = deployment.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = (["data"] + Array(parts.dropFirst(start))).joined(separator: "/").lowercased()
        components?.path = "/" + (prefix.isEmpty ? "" : prefix + "/") + path + ".json"
        components?.query = nil
        components?.fragment = nil
        return components?.url
    }

    static func document(data: Data, pageURL: URL) -> ExtractedDocument? {
        guard let node = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              node["schemaVersion"] != nil, node["identifier"] is [String: Any] else { return nil }
        let references = node["references"] as? [String: [String: Any]] ?? [:]
        var headingAnchors: [ExtractedHeadingAnchor] = []
        let metadata = node["metadata"] as? [String: Any] ?? [:]
        func linkURL(_ raw: String) -> String {
            // DocC reference URLs are relative to the deployment base, e.g.
            // /documentation/swift under https://docs.swift.org/latest/.
            var target = raw
            if raw.hasPrefix("/documentation") || raw.hasPrefix("/tutorials"),
               let range = pageURL.path.range(of: "/documentation") ?? pageURL.path.range(of: "/tutorials") {
                target = String(pageURL.path[..<range.lowerBound]) + raw
            }
            return URL(string: target, relativeTo: pageURL)?.absoluteURL.absoluteString ?? raw
        }
        func inline(_ items: [[String: Any]], depth: Int = 0) -> String {
            guard depth < 16 else { return "" }
            return items.map { item -> String in
                let text = item["text"] as? String ?? item["code"] as? String ?? ""
                switch item["type"] as? String {
                case "codeVoice": return "`\(text)`"
                case "reference":
                    guard let id = item["identifier"] as? String else { return text }
                    let ref = references[id] ?? [:]
                    let label = item["overridingTitle"] as? String ?? ref["title"] as? String ?? text
                    let raw = ref["url"] as? String ?? (id.hasPrefix("http") ? id : "")
                    return raw.isEmpty ? label : "[\(label)](\(linkURL(raw)))"
                case "emphasis": return "*" + inline(item["inlineContent"] as? [[String: Any]] ?? [], depth: depth + 1) + "*"
                case "strong": return "**" + inline(item["inlineContent"] as? [[String: Any]] ?? [], depth: depth + 1) + "**"
                default: return text
                }
            }.joined()
        }
        func blocks(_ items: [[String: Any]], depth: Int = 0) -> String {
            guard depth < 16 else { return "" }
            return items.compactMap { item -> String? in
                switch item["type"] as? String {
                case "paragraph": return inline(item["inlineContent"] as? [[String: Any]] ?? [])
                case "heading":
                    if let title = item["text"] as? String, let anchor = item["anchor"] as? String {
                        headingAnchors.append(.init(title: title, fragment: anchor))
                    }
                    let level = max(1, min(6, item["level"] as? Int ?? 2))
                    return String(repeating: "#", count: level) + " " + (item["text"] as? String ?? "")
                case "codeListing":
                    return "```" + (item["syntax"] as? String ?? "") + "\n" + (item["code"] as? [String] ?? []).joined(separator: "\n") + "\n```"
                case "unorderedList", "orderedList":
                    return (item["items"] as? [[String: Any]] ?? []).enumerated().map { index, entry in
                        let prefix = item["type"] as? String == "orderedList" ? "\(index + 1). " : "- "
                        return prefix + blocks(entry["content"] as? [[String: Any]] ?? [], depth: depth + 1).replacingOccurrences(of: "\n", with: "\n  ")
                    }.joined(separator: "\n")
                case "aside": return blocks(item["content"] as? [[String: Any]] ?? [], depth: depth + 1)
                default: return nil
                }
            }.filter { !$0.isEmpty }.joined(separator: "\n\n")
        }
        var sections: [String] = []
        let abstract = inline(node["abstract"] as? [[String: Any]] ?? [])
        if !abstract.isEmpty { sections.append(abstract) }
        for section in node["primaryContentSections"] as? [[String: Any]] ?? [] {
            for declaration in section["declarations"] as? [[String: Any]] ?? [] {
                let tokens = declaration["tokens"] as? [[String: Any]] ?? []
                let code = tokens.compactMap { $0["text"] as? String }.joined()
                if !code.isEmpty {
                    let language = (declaration["languages"] as? [String])?.first ?? ""
                    sections.append("```" + language + "\n" + code + "\n```")
                }
            }
            if let parameters = section["parameters"] as? [[String: Any]], !parameters.isEmpty {
                var descriptions = ["## Parameters"]
                for parameter in parameters {
                    if let name = parameter["name"] as? String { descriptions.append("### `" + name + "`") }
                    let content = blocks(parameter["content"] as? [[String: Any]] ?? [])
                    if !content.isEmpty { descriptions.append(content) }
                }
                sections.append(descriptions.joined(separator: "\n\n"))
            }
            let text = blocks(section["content"] as? [[String: Any]] ?? [])
            if !text.isEmpty { sections.append(text) }
        }
        for topic in node["topicSections"] as? [[String: Any]] ?? [] {
            var lines: [String] = []
            if let title = topic["title"] as? String {
                lines.append("## " + title)
                if let anchor = topic["anchor"] as? String { headingAnchors.append(.init(title: title, fragment: anchor)) }
            }
            for id in topic["identifiers"] as? [String] ?? [] {
                guard let ref = references[id], let title = ref["title"] as? String, let url = ref["url"] as? String else { continue }
                var line = "- [\(title)](\(linkURL(url)))"
                let summary = inline(ref["abstract"] as? [[String: Any]] ?? [])
                if !summary.isEmpty { line += " — " + summary }
                lines.append(line)
            }
            if !lines.isEmpty { sections.append(lines.joined(separator: "\n\n")) }
        }
        let body = sections.joined(separator: "\n\n")
        guard !body.isEmpty else { return nil }
        var document = ExtractedDocument(title: metadata["title"] as? String, kind: "documentation", extractor: "payload/docc", body: body)
        document.headingAnchors = headingAnchors
        return document
    }
}

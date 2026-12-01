// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// Derived from Defuddle; upstream MIT notice: LICENSES/Defuddle-MIT.txt
import Foundation
import SwiftSoup

enum DefuddleMarkdownRenderer {
    static func render(html: String, baseURL: URL?) throws -> String {
        let document = try SwiftSoup.parseBodyFragment(html, baseURL?.absoluteString ?? "")
        let body = document.body()
        let markdown = try renderNodes(body?.getChildNodes() ?? [], baseURL: baseURL, listDepth: 0, inPreformatted: false)
        return normalize(markdown)
    }

    private static func renderNodes(
        _ nodes: [Node],
        baseURL: URL?,
        listDepth: Int,
        inPreformatted: Bool
    ) throws -> String {
        try nodes.map { try renderNode($0, baseURL: baseURL, listDepth: listDepth, inPreformatted: inPreformatted) }
            .joined()
    }

    private static func renderNode(
        _ node: Node,
        baseURL: URL?,
        listDepth: Int,
        inPreformatted: Bool
    ) throws -> String {
        if let textNode = node as? TextNode {
            let text = textNode.getWholeText()
            // Collapse whitespace runs but preserve boundary spaces — trimming
            // here destroys the separator between text and an adjacent inline
            // element ("see <a>RSS</a>" must not become "see[RSS]").
            return inPreformatted ? text : escapeInline(collapseWhitespace(text))
        }

        guard let element = node as? Element else { return "" }
        let tag = element.tagName().lowercased()

        switch tag {
        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = max(1, min(6, Int(String(tag.dropFirst())) ?? 2))
            let inner = normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))
            return "\n\n" + String(repeating: "#", count: level) + " " + inner + "\n\n"
        case "p":
            let inner = normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))
            return inner.isEmpty ? "" : "\n\n\(inner)\n\n"
        case "br":
            return inPreformatted ? "\n" : "  \n"
        case "hr":
            return "\n\n---\n\n"
        case "strong", "b":
            return "**\(normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false)))**"
        case "em", "i":
            return "*\(normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false)))*"
        case "code":
            if let parent = element.parent(), parent.tagName().lowercased() == "pre" {
                return try element.text()
            }
            return "`\(try element.text())`"
        case "pre":
            let code = try element.select("code").first()
            let codeText: String
            if let code, let text = try? code.text() {
                codeText = text
            } else {
                codeText = try element.text()
            }

            let codeDataLang: String?
            if let code {
                codeDataLang = try? code.attr("data-lang")
            } else {
                codeDataLang = nil
            }

            let codeClassName = (try? code?.className()) ?? ""
            let elementClassName = try element.className()
            let language = codeDataLang?.nonEmpty
                ?? codeLanguage(from: codeClassName)
                ?? codeLanguage(from: elementClassName)
            if let language {
                return "\n\n```\(language)\n\(codeText)\n```\n\n"
            }
            return "\n\n```\n\(codeText)\n```\n\n"
        case "blockquote":
            let inner = normalize(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))
            guard !inner.isEmpty else { return "" }
            return "\n\n" + inner.split(separator: "\n", omittingEmptySubsequences: false)
                .map { "> \($0)" }
                .joined(separator: "\n") + "\n\n"
        case "a":
            let text = normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))
            let href = resolveURL(try element.attr("href"), baseURL: baseURL)
            guard let href else { return text }
            // Anchors with no rendered text are almost always wrappers around
            // stripped images (badges, icons); a bare URL adds tokens, not
            // information. Drop them.
            guard !text.isEmpty else { return "" }
            return "[\(text)](\(href.absoluteString))"
        case "img":
            if let src = resolveURL(try element.attr("src"), baseURL: baseURL) {
                let alt = escapeInline(try element.attr("alt"))
                return "![\(alt)](\(src.absoluteString))"
            }
            return ""
        case "ul":
            return try renderList(element, ordered: false, baseURL: baseURL, depth: listDepth)
        case "ol":
            return try renderList(element, ordered: true, baseURL: baseURL, depth: listDepth)
        case "li":
            let indent = String(repeating: "  ", count: listDepth)
            let inlineChildren = element.getChildNodes().filter { node in
                guard let child = node as? Element else { return true }
                let childTag = child.tagName().lowercased()
                return childTag != "ul" && childTag != "ol"
            }
            let nestedLists = element.getChildNodes().compactMap { $0 as? Element }.filter {
                let tag = $0.tagName().lowercased()
                return tag == "ul" || tag == "ol"
            }

            let text = normalizeInlineWhitespace(try renderNodes(inlineChildren, baseURL: baseURL, listDepth: listDepth + 1, inPreformatted: false))
            var output = indent + "- " + text + "\n"
            for nested in nestedLists {
                output += try renderNode(nested, baseURL: baseURL, listDepth: listDepth + 1, inPreformatted: false)
            }
            return output
        case "table":
            return try renderTable(element)
        case "thead", "tbody", "tfoot", "tr", "td", "th":
            return try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false)
        case "figure", "section", "article", "main", "div":
            return "\n" + (try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false)) + "\n"
        case "sup":
            return "^(\(normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))))"
        case "sub":
            return "~(\(normalizeInlineWhitespace(try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false))))"
        default:
            return try renderNodes(element.getChildNodes(), baseURL: baseURL, listDepth: listDepth, inPreformatted: false)
        }
    }

    private static func renderList(_ element: Element, ordered: Bool, baseURL: URL?, depth: Int) throws -> String {
        let items = element.children().array().filter { $0.tagName().lowercased() == "li" }
        guard !items.isEmpty else { return "" }

        let start = Int(try element.attr("start")) ?? 1
        let rendered = try items.enumerated().map { index, item -> String in
            let indent = String(repeating: "  ", count: depth)
            let marker = ordered ? "\(start + index)." : "-"

            let inlineChildren = item.getChildNodes().filter { node in
                guard let child = node as? Element else { return true }
                let childTag = child.tagName().lowercased()
                return childTag != "ul" && childTag != "ol"
            }
            let nestedLists = item.getChildNodes().compactMap { $0 as? Element }.filter {
                let tag = $0.tagName().lowercased()
                return tag == "ul" || tag == "ol"
            }

            let text = normalizeInlineWhitespace(try renderNodes(inlineChildren, baseURL: baseURL, listDepth: depth + 1, inPreformatted: false))
            var output = indent + marker + " " + text + "\n"
            for nested in nestedLists {
                output += try renderNode(nested, baseURL: baseURL, listDepth: depth + 1, inPreformatted: false)
            }
            return output
        }.joined()

        return "\n" + rendered + "\n"
    }

    private static func renderTable(_ element: Element) throws -> String {
        let rows = try element.select("tr").array()
        guard !rows.isEmpty else { return "" }

        let cells: [[String]] = try rows.map { row in
            try row.select("th, td").array().map { cell in
                escapeInline(normalizeInlineWhitespace(try cell.text()).replacingOccurrences(of: "|", with: "\\|"))
            }
        }

        guard let first = cells.first, !first.isEmpty else { return "" }
        let header = "| " + first.joined(separator: " | ") + " |"
        let separator = "| " + Array(repeating: "---", count: first.count).joined(separator: " | ") + " |"
        let body = cells.dropFirst().map { "| " + $0.joined(separator: " | ") + " |" }.joined(separator: "\n")
        return "\n\n" + [header, separator, body].filter { !$0.isEmpty }.joined(separator: "\n") + "\n\n"
    }

    private static func resolveURL(_ value: String, baseURL: URL?) -> URL? {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if let absolute = URL(string: value), absolute.scheme != nil {
            return absolute
        }
        guard let baseURL else { return URL(string: value) }
        return URL(string: value, relativeTo: baseURL)?.absoluteURL
    }

    private static func codeLanguage(from className: String) -> String? {
        className.split(separator: " ")
            .map(String.init)
            .first { $0.hasPrefix("language-") }
            .map { String($0.dropFirst("language-".count)) }
    }

    private static func escapeInline(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "*", with: "\\*")
            .replacingOccurrences(of: "_", with: "\\_")
            .replacingOccurrences(of: "`", with: "\\`")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }

    /// Whitespace runs → single space, boundaries preserved (text nodes).
    private static func collapseWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }

    private static func normalizeInlineWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalize(_ markdown: String) -> String {
        markdown
            // Whitespace-only lines → empty (boundary spaces from text nodes),
            // but keep the two-space hard-break marker intact.
            .replacingOccurrences(of: "(?m)^[ \\t]+$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

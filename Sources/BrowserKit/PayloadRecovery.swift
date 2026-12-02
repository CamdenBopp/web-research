// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  PayloadRecovery.swift
//  BrowserKit
//
//  Spec §9 phase 1: before giving up on a page (or to backfill metadata),
//  look for structured content the server already serialized — JSON-LD
//  articles, Next.js __NEXT_DATA__, and generic window.__STATE__ objects.
//  Frameworks frequently ship the entire document this way; recovering it
//  costs zero execution and rescues most "JS-rendered" pages.
//

import Foundation
import SwiftSoup

enum PayloadRecovery {
    struct Recovered: Sendable {
        var title: String?
        var author: String?
        var published: String?
        var description: String?
        /// Body as HTML markup, when the payload carried markup.
        var bodyHTML: String?
        /// Body as plain text (e.g. JSON-LD articleBody).
        var bodyText: String?
        /// Provenance: "payload/json-ld", "payload/next-data", "payload/state".
        var source: String

        var hasSubstantialBody: Bool {
            let length = bodyHTML?.count ?? bodyText?.count ?? 0
            return length >= 400
        }
    }

    /// State-object globals worth scanning for (spec's framework payload list,
    /// minus the ones with dedicated handling).
    private static let stateGlobals = [
        "__INITIAL_STATE__", "__PRELOADED_STATE__", "__APOLLO_STATE__",
        "__NUXT__", "__remixContext", "__STATE__",
    ]

    private static let bodyKeys: Set<String> = [
        "articlebody", "body", "bodyhtml", "body_html", "content", "contenthtml",
        "content_html", "html", "richtext", "rendered", "markup", "text",
    ]
    private static let titleKeys: Set<String> = ["headline", "title", "seotitle"]
    private static let authorKeys: Set<String> = ["author", "byline", "creator", "authorname"]
    private static let dateKeys: Set<String> = [
        "datepublished", "publishedat", "published_at", "pubdate", "published",
        "datecreated", "displaydate",
    ]

    /// Best recovered payload for the page, or nil when nothing structured
    /// was found. JSON-LD wins over framework payloads when both have bodies
    /// (it is typed, not guessed).
    static func recover(html: String, url: URL) -> Recovered? {
        let document = try? SwiftSoup.parse(html, url.absoluteString)

        var candidates: [Recovered] = []
        if let document, let jsonLD = recoverJSONLD(document: document) {
            candidates.append(jsonLD)
        }
        if let document, let next = recoverNextData(document: document) {
            candidates.append(next)
        }
        if let document, let island = recoverJSONScripts(document: document) {
            candidates.append(island)
        }
        if let state = recoverStateObjects(html: html) {
            candidates.append(state)
        }

        guard !candidates.isEmpty else { return nil }
        // Prefer a substantial body; among those, keep declaration order
        // (JSON-LD → __NEXT_DATA__ → JSON island → state). Otherwise best metadata carrier.
        if let withBody = candidates.first(where: { $0.hasSubstantialBody }) {
            return withBody
        }
        return candidates.max { metadataFieldCount($0) < metadataFieldCount($1) }
    }

    private static func metadataFieldCount(_ r: Recovered) -> Int {
        [r.title, r.author, r.published, r.description].compactMap { $0 }.count
    }

    // MARK: - JSON-LD

    private static let articleTypes: Set<String> = [
        "article", "newsarticle", "blogposting", "techarticle", "reportagenewsarticle",
        "scholarlyarticle", "report", "recipe", "liveblogposting",
    ]

    private static func recoverJSONLD(document: Document) -> Recovered? {
        for script in ScriptElements.withType("application/ld+json", in: document) {
            guard let raw = try? script.html(), !raw.isEmpty,
                  let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            else { continue }
            if let article = findArticleObject(in: json) {
                return recovered(fromJSONLD: article)
            }
        }
        return nil
    }

    /// Walk top-level values, arrays, and @graph containers for the first
    /// object typed as an article.
    private static func findArticleObject(in json: Any, depth: Int = 0) -> [String: Any]? {
        guard depth < 4 else { return nil }
        if let dict = json as? [String: Any] {
            if let type = dict["@type"] {
                let types: [String]
                if let s = type as? String { types = [s] }
                else if let a = type as? [String] { types = a }
                else { types = [] }
                if types.contains(where: { articleTypes.contains($0.lowercased()) }) {
                    return dict
                }
            }
            if let graph = dict["@graph"] {
                return findArticleObject(in: graph, depth: depth + 1)
            }
            return nil
        }
        if let array = json as? [Any] {
            for item in array {
                if let found = findArticleObject(in: item, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private static func recovered(fromJSONLD article: [String: Any]) -> Recovered {
        func names(_ value: Any?) -> String? {
            switch value {
            case let s as String:
                return s.isEmpty ? nil : s
            case let d as [String: Any]:
                return names(d["name"])
            case let a as [Any]:
                let parts = a.compactMap { names($0) }
                return parts.isEmpty ? nil : parts.joined(separator: ", ")
            default:
                return nil
            }
        }
        let types = (article["@type"] as? [String]) ?? (article["@type"] as? String).map { [$0] } ?? []
        let recipe = types.contains { $0.lowercased() == "recipe" } ? recipeBody(article) : nil
        let body = recipe ?? (article["articleBody"] as? String)
        return Recovered(
            title: (article["headline"] as? String) ?? (article["name"] as? String),
            author: names(article["author"]),
            published: article["datePublished"] as? String,
            description: article["description"] as? String,
            bodyHTML: nil,
            bodyText: (body?.isEmpty == false) ? body : nil,
            source: recipe == nil ? "payload/json-ld" : "payload/json-ld/recipe"
        )
    }

    /// Recipe prose often lives outside the container selected by old site rules.
    /// Recover the typed ingredients and steps rather than returning only the intro.
    private static func recipeBody(_ recipe: [String: Any]) -> String? {
        func plain(_ text: String) -> String {
            (try? SwiftSoup.parseBodyFragment(text).text()) ?? text
        }
        func steps(_ value: Any?, depth: Int = 0) -> [String] {
            guard depth < 8 else { return [] }
            if let text = value as? String { return [plain(text)] }
            if let array = value as? [Any] { return array.flatMap { steps($0, depth: depth + 1) } }
            if let object = value as? [String: Any] {
                if let items = object["itemListElement"] { return steps(items, depth: depth + 1) }
                if let text = object["text"] as? String { return [plain(text)] }
            }
            return []
        }
        let ingredients = (recipe["recipeIngredient"] as? [String] ?? []).map(plain).filter { !$0.isEmpty }
        let instructions = steps(recipe["recipeInstructions"]).filter { !$0.isEmpty }
        guard !ingredients.isEmpty, !instructions.isEmpty else { return nil }
        var sections: [String] = []
        if let description = recipe["description"] as? String { sections.append(plain(description)) }
        sections.append("## Ingredients\n\n" + ingredients.map { "- " + $0 }.joined(separator: "\n"))
        sections.append("## Directions\n\n" + instructions.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n\n"))
        return sections.joined(separator: "\n\n")
    }

    // MARK: - Next.js

    private static func recoverNextData(document: Document) -> Recovered? {
        guard let script = ScriptElements.withID("__NEXT_DATA__", in: document),
              let raw = try? script.html(), !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data)
        else { return nil }
        return deepSearch(json, source: "payload/next-data")
    }

    // MARK: - Generic JSON data islands

    /// Content frameworks increasingly serialize into `<script type="application/json">`
    /// blobs (SvelteKit, Astro, Shopify Hydrogen, structured data islands) rather
    /// than a `window.__X__` global. Scan every such script (past the ones with
    /// dedicated handling) and deep-search it for a body/metadata — zero execution.
    private static func recoverJSONScripts(document: Document) -> Recovered? {
        var best: Recovered?
        for script in ScriptElements.withType("application/json", in: document) {
            let id = (try? script.attr("id")) ?? ""
            if id == "__NEXT_DATA__" { continue } // dedicated handler wins for this one
            guard let raw = try? script.html(), raw.count > 40,
                  let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                  let found = deepSearch(json, source: "payload/json-island")
            else { continue }
            if found.hasSubstantialBody { return found }
            if best == nil || metadataFieldCount(found) > metadataFieldCount(best!) { best = found }
        }
        return best
    }

    // MARK: - Generic state objects

    private static func recoverStateObjects(html: String) -> Recovered? {
        // Byte-level containment check before any character-level work. The
        // names are ASCII with no canonically equivalent spellings, so this
        // finds everything Foundation's contains did. A byte hit Foundation
        // would reject (a combining mark fused onto the last "_") also fails
        // the `\s*=` the regex below requires.
        let present = stateGlobals.filter { UTF8Search.contains($0, in: html) }
        guard !present.isEmpty else { return nil }
        let chars = Array(html)
        let text = html as NSString

        for name in present {
            // window.__X__ = {...}  or  __X__ = {...}
            let pattern = "(?:window\\.)?\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*"
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: text.length))
            else { continue }
            // NSRange is UTF-16-based; recover the Character index safely.
            guard let range = Range(match.range, in: html) else { continue }
            let startIndex = html.distance(from: html.startIndex, to: range.upperBound)
            guard startIndex < chars.count, chars[startIndex] == "{" || chars[startIndex] == "[",
                  let slice = JSLiteral.balancedSlice(in: chars, from: startIndex),
                  let value = JSLiteral.parse(slice)
            else { continue }
            if let found = deepSearch(value, source: "payload/state") {
                return found
            }
        }
        return nil
    }

    // MARK: - Deep search over recovered trees

    /// Walk a JSON-ish tree collecting the best body candidate and the first
    /// plausible metadata fields. Bounded: this runs on multi-megabyte
    /// Apollo caches.
    private static func deepSearch(_ root: Any, source: String) -> Recovered? {
        var best: (score: Int, text: String, isHTML: Bool)?
        var title: String?
        var author: String?
        var published: String?
        var description: String?
        var visited = 0

        func consider(key: String, value: String) {
            let normalized = key.lowercased().replacingOccurrences(of: "-", with: "")
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            if titleKeys.contains(normalized), title == nil, trimmed.count < 300 {
                title = trimmed
            }
            if dateKeys.contains(normalized), published == nil, trimmed.count < 60 {
                published = trimmed
            }
            if normalized == "description", description == nil, trimmed.count < 1000 {
                description = trimmed
            }
            if authorKeys.contains(normalized), author == nil, trimmed.count < 200 {
                author = trimmed
            }

            guard trimmed.count >= 400 else { return }
            // Opaque asset manifests and numeric hydration tables are not prose,
            // even when they happen to be the longest string on a page.
            let words = trimmed.split(whereSeparator: { $0.isWhitespace })
            let proseWords = words.filter { word in
                let token = word.trimmingCharacters(in: .punctuationCharacters)
                return token.count >= 2 && token.contains(where: { $0.isLetter }) &&
                    !word.contains("/") && !word.contains("\\") && !word.contains(":")
            }.count
            guard proseWords >= 12 else { return }
            let looksHTML = trimmed.contains("<p") || trimmed.contains("</") || trimmed.contains("<br")
            guard bodyKeys.contains(normalized) || looksHTML else { return }
            var score = trimmed.count
            if bodyKeys.contains(normalized) { score += 100_000 }
            if looksHTML { score += 50_000 }
            if best == nil || score > best!.score {
                best = (score, trimmed, looksHTML)
            }
        }

        func walk(_ node: Any, key: String?, depth: Int) {
            guard depth < 16, visited < 40_000 else { return }
            visited += 1
            switch node {
            case let s as String:
                if let key { consider(key: key, value: s) }
            case let dict as [String: Any]:
                // author: {name:} pattern
                if let key, authorKeys.contains(key.lowercased()),
                   let name = dict["name"] as? String, author == nil {
                    author = name
                }
                for (k, v) in dict {
                    walk(v, key: k, depth: depth + 1)
                }
            case let array as [Any]:
                for item in array {
                    walk(item, key: key, depth: depth + 1)
                }
            default:
                break
            }
        }

        walk(root, key: nil, depth: 0)

        guard best != nil || title != nil || published != nil else { return nil }
        return Recovered(
            title: title,
            author: author,
            published: published,
            description: description,
            bodyHTML: best?.isHTML == true ? best?.text : nil,
            bodyText: best?.isHTML == false ? best?.text : nil,
            source: source
        )
    }
}

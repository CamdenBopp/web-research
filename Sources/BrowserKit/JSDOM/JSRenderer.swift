// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  JSRenderer.swift
//  BrowserKit — JSDOM tier
//
//  Orchestrates a JS-free "render": parse HTML into a live tree, run its inline
//  and same-site scripts through the Swift interpreter against a minimal DOM,
//  drain the bounded event loop, then serialize the mutated tree back to HTML for
//  the extractor chain. Failures are diagnostics, never fabricated content.
//

import Foundation
import JSToSwiftKit

/// The outcome of a render attempt.
struct JSRenderResult {
    /// The mutated document serialized back to HTML.
    let html: String
    /// How many scripts ran, and how many were skipped (parse error, budget, etc.).
    let scriptsRun: Int
    let scriptsSkipped: Int
    /// Unsupported constructs, caught throws, and budget notes — surfaced, not hidden.
    let diagnostics: [String]
    /// Client-side navigations the page requested (location.replace/assign/href=).
    let navigations: [String]
}

enum JSRenderer {
    /// Executable script types. Everything else (application/json, ld+json, a
    /// template) is data, not code, and is left untouched.
    private static let executableTypes: Set<String> = [
        "", "text/javascript", "application/javascript", "application/ecmascript",
        "text/ecmascript", "module",
    ]

    /// Renders `html` for `url`. `transport` may be nil to deny network (inline
    /// scripts still run). Bounded by `limits`.
    static func render(html: String,
                       url: URL,
                       transport: (any HTTPTransport)?,
                       limits: EvaluationLimits = .default) async -> JSRenderResult {
        let document = HTMLParsing.parseDocument(html)
        let interpreter = JSInterpreter(limits: limits)
        interpreter.installDOM(document: document, baseURL: url, transport: transport)

        // Collect scripts in document order before running (we execute post-parse).
        var scriptNodes: [DOMNode] = []
        document.forEachElement { node in
            guard node.name == "script" else { return }
            let type = (node.attribute("type") ?? "").lowercased()
            guard executableTypes.contains(type) else { return }
            scriptNodes.append(node)
        }

        var run = 0
        var skipped = 0
        var externalFetched = 0

        for node in scriptNodes {
            let isModule = (node.attribute("type") ?? "").lowercased() == "module"
            let source: String
            var moduleBase = url // inline modules resolve imports against the page URL
            if let src = node.attribute("src"), !src.isEmpty {
                guard externalFetched < limits.maxExternalScripts,
                      let scriptURL = resolve(src, base: url),
                      sameSite(scriptURL, base: url),
                      let transport else {
                    interpreter.note("skipped external script \(src)")
                    skipped += 1
                    continue
                }
                externalFetched += 1
                switch await fetchScript(scriptURL, transport: transport, limit: limits.maxScriptBytes) {
                case .script(let fetched):
                    source = fetched
                case .notJavaScript(let reason):
                    interpreter.note("skipped external script \(src): \(reason)")
                    skipped += 1
                    continue
                case .failed:
                    interpreter.note("failed to fetch script \(src)")
                    skipped += 1
                    continue
                }
                moduleBase = scriptURL // an external module resolves imports against its own URL
            } else {
                source = node.textContent
            }

            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            guard source.utf8.count <= limits.maxScriptBytes else {
                interpreter.note("skipped oversized script (\(source.utf8.count) bytes)")
                skipped += 1
                continue
            }

            do {
                let statements = try Parser.parseStatements(source)
                if isModule {
                    await interpreter.runModuleScript(statements, baseURL: moduleBase)
                } else {
                    await interpreter.runScript(statements)
                }
                run += 1
            } catch {
                // A parse failure skips this one script; other scripts and the page
                // still proceed.
                interpreter.note("could not parse a script: \(error)")
                skipped += 1
            }
        }

        await interpreter.runEventLoop()

        return JSRenderResult(
            html: HTMLParsing.serialize(document),
            scriptsRun: run,
            scriptsSkipped: skipped,
            diagnostics: interpreter.diagnostics,
            navigations: interpreter.dom?.navigations ?? []
        )
    }

    // MARK: Helpers

    private static func resolve(_ string: String, base: URL) -> URL? {
        if let absolute = URL(string: string), absolute.scheme != nil { return absolute }
        return URL(string: string, relativeTo: base)?.absoluteURL
    }

    private static func sameSite(_ url: URL, base: URL) -> Bool {
        guard let scheme = url.scheme, scheme == "http" || scheme == "https",
              let host = url.host, let baseHost = base.host else { return false }
        return host == baseHost || host.hasSuffix("." + baseHost) || baseHost.hasSuffix("." + host)
    }

    /// The outcome of fetching an external script. A same-site `.js` URL that
    /// soft-404s to an HTML error page must not be fed to the JS parser: it burns
    /// parse budget and files a misleading "could not parse a script" diagnostic.
    /// So we distinguish a genuine script from a non-JS response from a hard failure.
    private enum FetchedScript {
        case script(String)
        case notJavaScript(String) // reason, surfaced as a diagnostic
        case failed
    }

    private static func fetchScript(_ url: URL, transport: any HTTPTransport, limit: Int) async -> FetchedScript {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await transport.data(for: request) else { return .failed }
        if let http = response as? HTTPURLResponse {
            if !(200..<300 ~= http.statusCode) { return .failed }
            if let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               contentType.contains("text/html") || contentType.contains("application/xhtml") {
                let label = contentType.split(separator: ";").first.map(String.init) ?? contentType
                return .notJavaScript("served \(label), not JavaScript")
            }
        }
        guard data.count <= limit else { return .failed }
        let text = String(decoding: data, as: UTF8.self)
        if looksLikeHTML(text) { return .notJavaScript("response body is HTML, not JavaScript") }
        return .script(text)
    }

    /// A body whose first non-whitespace character is `<` followed by a letter,
    /// `!`, or `/` is markup (a tag, doctype/comment, or closing tag). No valid
    /// JavaScript statement begins with `<`, so this only ever catches error pages.
    private static func looksLikeHTML(_ text: String) -> Bool {
        var body = Substring(text)
        if body.first == "\u{FEFF}" { body = body.dropFirst() } // strip a UTF-8 BOM
        body = body.drop(while: { $0.isWhitespace })
        guard body.first == "<", let second = body.dropFirst().first else { return false }
        return second.isLetter || second == "!" || second == "/"
    }
}

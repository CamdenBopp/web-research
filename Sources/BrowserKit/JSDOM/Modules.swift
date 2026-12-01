// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  Modules.swift
//  BrowserKit — JSDOM tier
//
//  A bounded ES-module loader. `type="module"` scripts run in their own scope;
//  `import` resolves relative/same-site specifiers by fetching and running the
//  target module (cached), then binds the requested names. Bare specifiers (e.g.
//  "react") and cross-site or over-budget modules resolve to empty exports with a
//  diagnostic — the importing module still runs as far as it can. Failure is never
//  fabricated content.
//

import Foundation
import JSToSwiftKit

extension JSInterpreter {
    /// Runs a `type="module"` script in a fresh module scope rooted at `baseURL`.
    func runModuleScript(_ statements: [Statement], baseURL: URL) async {
        let scope = Scope(parent: globalScope)
        scope.moduleExports = [:]
        scope.moduleBaseURL = baseURL
        do {
            try await execStatements(statements, scope)
        } catch let thrown as JSThrow {
            note("uncaught in module: \(describe(thrown.value))")
        } catch let limit as EvaluationLimitExceeded {
            note(limit.description)
        } catch {
            note("module error: \(error)")
        }
    }

    /// Loads the module named by `path` (relative to the importing scope's module
    /// URL) and returns its exports. Cached per absolute URL.
    func loadModule(_ path: String, from scope: Scope) async -> [String: JSValue] {
        guard let dom else { return [:] }
        guard let url = resolveModuleURL(path, from: scope) else {
            note("skipped bare/unresolvable import '\(path)'")
            return [:]
        }
        let key = url.absoluteString
        if let cached = dom.moduleCache[key] { return cached }

        guard dom.moduleDepth < 12 else { note("import graph too deep at '\(path)'"); return [:] }
        guard dom.moduleFetches < limits.maxExternalScripts else { note("import budget reached at '\(path)'"); return [:] }
        guard sameSite(url) else { note("skipped cross-site import '\(path)'"); dom.moduleCache[key] = [:]; return [:] }
        guard let transport else { dom.moduleCache[key] = [:]; return [:] }

        dom.moduleFetches += 1
        dom.moduleDepth += 1
        defer { dom.moduleDepth -= 1 }

        // Cache an empty result up front so a cycle terminates.
        dom.moduleCache[key] = [:]

        guard let source = await fetchModuleSource(url, transport: transport),
              let statements = try? Parser.parseStatements(source) else {
            note("could not load module '\(path)'")
            return [:]
        }

        let scope = Scope(parent: globalScope)
        scope.moduleExports = [:]
        scope.moduleBaseURL = url
        do {
            try await execStatements(statements, scope)
        } catch let thrown as JSThrow {
            note("in module '\(path)': \(describe(thrown.value))")
        } catch {
            note("in module '\(path)': \(error)")
        }
        let exports = scope.moduleExports ?? [:]
        dom.moduleCache[key] = exports
        return exports
    }

    private func resolveModuleURL(_ path: String, from scope: Scope) -> URL? {
        // Only path-like specifiers resolve; bare specifiers ("react") do not.
        guard path.hasPrefix("./") || path.hasPrefix("../") || path.hasPrefix("/") || path.hasPrefix("http://") || path.hasPrefix("https://") else {
            return nil
        }
        let base = scope.moduleURL() ?? dom?.baseURL
        return URL(string: path, relativeTo: base)?.absoluteURL
    }

    private func sameSite(_ url: URL) -> Bool {
        guard let scheme = url.scheme, scheme == "http" || scheme == "https",
              let host = url.host, let base = dom?.baseURL.host else { return false }
        return host == base || host.hasSuffix("." + base) || base.hasSuffix("." + host)
    }

    private func fetchModuleSource(_ url: URL, transport: any HTTPTransport) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(searchBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await transport.data(for: request) else { return nil }
        if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300 ~= status) { return nil }
        guard data.count <= limits.maxScriptBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

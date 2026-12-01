// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// test_url evaluation harness (ROADMAP "sequencing" step 1).
//
// The bundled ftr-site-config rules carry author-maintained `test_url:`
// lines — a page the rule is known to work on — and sometimes
// `test_contains:` strings the extraction must include. This harness samples
// them deterministically, runs each through the full BrowserKit pipeline,
// and prints a scoreboard.
//
// Usage: bkeval [count] [--host <substring>] [--verbose]
//   count defaults to 40; --host filters to matching config hosts.

import BrowserKit
import Foundation
import SiteConfigData

struct EvalCase: Sendable {
    let host: String
    let url: URL
    let contains: [String]
}

struct EvalOutcome: Sendable {
    let evalCase: EvalCase
    let error: String?
    let extractor: String
    let bodyLength: Int
    let thin: Bool
    let containsPassed: Bool?
    let cnnDuration: TimeInterval
}

// FNV-1a for a deterministic, process-independent sample order.
func fnv1a(_ s: String) -> UInt64 {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in s.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    return hash
}

func loadCases(from directory: URL) -> [EvalCase] {
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
    var cases: [EvalCase] = []
    for file in files.sorted() where file.hasSuffix(".txt") && file != "global.txt" {
        let host = String(file.dropLast(4))
        // Wildcard configs (.example.com.txt) have no canonical test host of
        // their own; keep them — the test_url names the real page.
        guard let text = try? String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8) else { continue }
        // test_contains lines apply to the test_url they follow; keep the
        // pairs together and prefer a URL that has assertions.
        var pairs: [(url: URL, contains: [String])] = []
        for line in text.components(separatedBy: .newlines) {
            if line.hasPrefix("test_url:") {
                let raw = line.dropFirst("test_url:".count).trimmingCharacters(in: .whitespaces)
                if let url = URL(string: raw), url.scheme == "http" || url.scheme == "https" {
                    pairs.append((url, []))
                }
            } else if line.hasPrefix("test_contains:"), !pairs.isEmpty {
                let raw = line.dropFirst("test_contains:".count).trimmingCharacters(in: .whitespaces)
                if !raw.isEmpty { pairs[pairs.count - 1].contains.append(raw) }
            }
        }
        if let chosen = pairs.first(where: { !$0.contains.isEmpty }) ?? pairs.first {
            cases.append(EvalCase(host: host, url: chosen.url, contains: chosen.contains))
        }
    }
    return cases
}

func stripFrontMatter(_ text: String) -> (extractor: String, body: String) {
    var extractor = "?"
    guard text.hasPrefix("---\n") else { return (extractor, text) }
    let lines = text.components(separatedBy: "\n")
    var bodyStart = 0
    for (i, line) in lines.enumerated() where i > 0 {
        if line.hasPrefix("extractor: ") {
            extractor = line.dropFirst("extractor: ".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        if line == "---" { bodyStart = i + 1; break }
    }
    return (extractor, lines[bodyStart...].joined(separator: "\n"))
}

// MARK: - Argument parsing

var args = Array(CommandLine.arguments.dropFirst())
var verbose = false
var hostFilters: [String] = []
var count = 40
var cassetteDir: String?
var cassetteMode: CassetteMode = .replay
var index = 0
while index < args.count {
    switch args[index] {
    case "--verbose":
        verbose = true
    case "--host":
        index += 1
        if index < args.count { hostFilters.append(args[index].lowercased()) }
    case "--record", "--replay":
        cassetteMode = args[index] == "--record" ? .record : .replay
        index += 1
        if index < args.count { cassetteDir = args[index] }
    default:
        count = Int(args[index]) ?? count
    }
    index += 1
}

let session: PageSession? = cassetteDir.map {
    PageSession(cassetteDirectory: URL(fileURLWithPath: $0), mode: cassetteMode)
}

guard let directory = SiteConfigData.directoryURL else {
    print("no bundled site-config directory")
    exit(1)
}

var cases = loadCases(from: directory)
if !hostFilters.isEmpty {
    cases = cases.filter { c in hostFilters.contains { c.host.contains($0) } }
}
cases.sort { fnv1a($0.host) < fnv1a($1.host) }
let sample = Array(cases.prefix(count))
print("Sampled \(sample.count) of \(cases.count) configs with a test_url\n")

// MARK: - Run

let outcomes: [EvalOutcome] = await withTaskGroup(of: EvalOutcome.self) { group in
    var pending = sample.makeIterator()
    var active = 0
    var results: [EvalOutcome] = []

    func launch(_ evalCase: EvalCase) {
        group.addTask {
            let start = Date()
            do {
                let result: PageFetch.Result
                if let session {
                    result = try await session.fetch(evalCase.url)
                } else {
                    result = try await PageFetch.fetch(evalCase.url)
                }
                let (extractor, body) = stripFrontMatter(result.text)
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                let contains: Bool? = evalCase.contains.isEmpty ? nil :
                    evalCase.contains.allSatisfy { result.text.range(of: $0, options: .caseInsensitive) != nil }
                return EvalOutcome(evalCase: evalCase, error: nil, extractor: extractor,
                                   bodyLength: trimmed.count,
                                   thin: trimmed.count < 200 || trimmed.contains("likely rendered with JavaScript"),
                                   containsPassed: contains,
                                   cnnDuration: Date().timeIntervalSince(start))
            } catch {
                return EvalOutcome(evalCase: evalCase, error: error.localizedDescription,
                                   extractor: "-", bodyLength: 0, thin: false,
                                   containsPassed: nil, cnnDuration: Date().timeIntervalSince(start))
            }
        }
    }

    while active < 8, let next = pending.next() { launch(next); active += 1 }
    while let outcome = await group.next() {
        results.append(outcome)
        if let next = pending.next() { launch(next) }
    }
    return results
}

// MARK: - Scoreboard

var ok = 0, thin = 0, errors = 0
var containsPass = 0, containsFail = 0
var byExtractor: [String: Int] = [:]

for outcome in outcomes.sorted(by: { $0.evalCase.host < $1.evalCase.host }) {
    let c = outcome.evalCase
    if let error = outcome.error {
        errors += 1
        print("ERR   \(c.host)  \(error)")
        continue
    }
    byExtractor[outcome.extractor, default: 0] += 1
    if outcome.thin {
        thin += 1
        print("THIN  \(c.host)  [\(outcome.extractor)] \(outcome.bodyLength) chars")
    } else {
        ok += 1
        if verbose { print("ok    \(c.host)  [\(outcome.extractor)] \(outcome.bodyLength) chars") }
    }
    if let passed = outcome.containsPassed {
        if passed { containsPass += 1 } else {
            containsFail += 1
            print("MISS  \(c.host)  test_contains not found: \(c.contains.joined(separator: " | "))")
        }
    }
}

print("""

== Scoreboard ==
fetched ok:   \(ok + thin) / \(outcomes.count)  (network/HTTP errors: \(errors))
substantial:  \(ok)   thin: \(thin)
test_contains: \(containsPass) passed, \(containsFail) missed (of \(containsPass + containsFail) checkable)
extractors:   \(byExtractor.sorted { $0.value > $1.value }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
""")

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
// Manual test harness: fetch URLs through the BrowserKit extraction pipeline
// and print the front matter plus a body sample. Not shipped in the app.

import BrowserKit
import Foundation

func summarize(_ text: String, full: Bool) {
    let lines = text.components(separatedBy: "\n")
    var inFrontMatter = false
    var bodyStart = 0
    if lines.first == "---" {
        inFrontMatter = true
        for (i, line) in lines.enumerated() where i > 0 {
            print("  \(line)")
            if line == "---" { bodyStart = i + 1; break }
        }
    }
    if !inFrontMatter { print("  (no front matter)") }
    let body = lines[min(bodyStart, lines.count)...].joined(separator: "\n")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    print("  body: \(body.count) chars")
    if full {
        print(body)
    } else {
        let sample = body.prefix(400).replacingOccurrences(of: "\n", with: "\n  | ")
        print("  | \(sample)")
    }
}

var args = Array(CommandLine.arguments.dropFirst())
var full = false
if let i = args.firstIndex(of: "--full") { full = true; args.remove(at: i) }
var session: PageSession?
for flag in ["--record", "--replay"] {
    if let i = args.firstIndex(of: flag), i + 1 < args.count {
        session = PageSession(cassetteDirectory: URL(fileURLWithPath: args[i + 1]),
                              mode: flag == "--record" ? .record : .replay)
        args.removeSubrange(i...(i + 1))
    }
}
guard !args.isEmpty else {
    print("usage: bkfetch [--full] [--record <dir> | --replay <dir>] <url> ...")
    exit(1)
}

for raw in args {
    guard let url = URL(string: raw) else {
        print("== \(raw): not a URL")
        continue
    }
    let start = Date()
    do {
        let result: PageFetch.Result
        if let session {
            result = try await session.fetch(url)
        } else {
            result = try await PageFetch.fetch(url)
        }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        print("== \(raw) [\(ms)ms]")
        summarize(result.text, full: full)
    } catch {
        print("== \(raw)")
        print("  ERROR: \(error.localizedDescription)")
    }
    print("")
}

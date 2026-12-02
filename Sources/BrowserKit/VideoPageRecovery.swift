// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// YouTube's initial player payload contains the public video description.
/// Recover it as a description, with no claim to have read a video transcript.
enum VideoPageRecovery {
    static func videoID(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        let path = url.path.split(separator: "/")
        let candidate: String?
        if host == "youtu.be" || host == "www.youtu.be" {
            candidate = path.count == 1 ? String(path[0]) : nil
        } else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if url.path == "/watch" {
                candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value
            } else {
                candidate = path.count == 2 && ["shorts", "embed", "live"].contains(String(path[0])) ? String(path[1]) : nil
            }
        } else { return nil }
        guard let candidate, candidate.utf8.count == 11,
              candidate.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return candidate
    }

    static func extract(html: String, url: URL) -> ExtractedDocument? {
        let expectedID = videoID(for: url)
        guard let expectedID, !expectedID.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"(?:var\s+|window\.)?ytInitialPlayerResponse\s*=\s*"#),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(match.range, in: html),
              let json = JSLiteral.balancedSlice(in: Array(html[range.upperBound...]), from: 0),
              let data = json.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let details = root["videoDetails"] as? [String: Any],
              details["videoId"] as? String == expectedID,
              let title = details["title"] as? String, !title.isEmpty else { return nil }
        let description = (details["shortDescription"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var document = ExtractedDocument(title: title, author: details["author"] as? String,
                                         kind: "video", extractor: "payload/youtube-description",
                                         body: description.isEmpty ? "No video description was provided." : "## Video description\n\n" + description)
        document.warnings.append("This is the video's description, not a transcript. The video's spoken and visual content has not been extracted.")
        return document
    }
}

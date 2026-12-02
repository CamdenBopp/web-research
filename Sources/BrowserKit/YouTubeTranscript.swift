// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Optional caption source. Core WebResearch has no YouTubeKit dependency.
/// Return nil when no transcript is available; throw on retrieval failures.
public protocol YouTubeTranscriptProvider: Sendable {
    func transcript(for videoID: String) async throws -> YouTubeTranscript?
    /// Stable provider/language/configuration identity for optional disk caching.
    /// Nil keeps transcript documents in memory only.
    var cacheIdentifier: String? { get }
}
public extension YouTubeTranscriptProvider { var cacheIdentifier: String? { nil } }

public struct YouTubeTranscript: Sendable, Codable, Equatable {
    public struct Segment: Sendable, Codable, Equatable {
        public var text: String
        public var startTime: TimeInterval
        public var duration: TimeInterval
        public init(text: String, startTime: TimeInterval, duration: TimeInterval = 0) {
            self.text = text
            self.startTime = startTime
            self.duration = duration
        }
    }
    public var videoID: String
    public var title: String?
    public var author: String?
    public var languageCode: String?
    public var isAutomaticallyGenerated: Bool
    public var isTranslated: Bool
    public var source: String
    public var segments: [Segment]

    public init(videoID: String, title: String? = nil, author: String? = nil,
                languageCode: String? = nil, isAutomaticallyGenerated: Bool = false,
                isTranslated: Bool = false, source: String = "youtube-captions", segments: [Segment]) {
        self.videoID = videoID
        self.title = title
        self.author = author
        self.languageCode = languageCode
        self.isAutomaticallyGenerated = isAutomaticallyGenerated
        self.isTranslated = isTranslated
        self.source = source
        self.segments = segments
    }

    enum ValidationError: LocalizedError {
        case wrongVideo, noSegments
        var errorDescription: String? {
            switch self {
            case .wrongVideo: return "The transcript provider returned captions for another video."
            case .noSegments: return "The transcript provider returned no usable caption segments."
            }
        }
    }

    func document(for expectedID: String, url: URL) throws -> ExtractedDocument {
        guard videoID == expectedID else { throw ValidationError.wrongVideo }
        let usable = segments.enumerated().filter { _, segment in
            !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            segment.startTime.isFinite && segment.startTime >= 0 && segment.startTime <= Double(Int32.max) &&
            segment.duration.isFinite && segment.duration >= 0
        }.sorted { lhs, rhs in
            lhs.element.startTime == rhs.element.startTime ? lhs.offset < rhs.offset : lhs.element.startTime < rhs.element.startTime
        }
        guard !usable.isEmpty else { throw ValidationError.noSegments }
        var lines = ["## Transcript"]
        if let languageCode, !languageCode.isEmpty { lines.append("Language: " + languageCode) }
        var spans: [ExtractedCitationSpan] = []
        var offset = lines.joined(separator: "\n\n").utf16.count
        for (_, segment) in usable {
            let seconds = Int(segment.startTime)
            let stamp = seconds >= 3600 ? String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                : String(format: "%02d:%02d", seconds / 60, seconds % 60)
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            var items = components?.queryItems?.filter { $0.name != "t" } ?? []
            items.append(URLQueryItem(name: "t", value: "\(seconds)s"))
            components?.queryItems = items
            let line = "[\(stamp)](\(components?.url?.absoluteString ?? url.absoluteString)) " + segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            offset += 2
            spans.append(ExtractedCitationSpan(range: .init(lowerBound: offset, upperBound: offset + line.utf16.count),
                startTime: segment.startTime, endTime: segment.startTime + segment.duration))
            lines.append(line); offset += line.utf16.count
        }
        var document = ExtractedDocument(title: title ?? "YouTube transcript", author: author,
                                         kind: "transcript", extractor: "transcript/" + source,
                                         body: lines.joined(separator: "\n\n"))
        document.citationSpans = spans
        document.warnings.append("Captions represent spoken text; visual content has not been extracted.")
        if isAutomaticallyGenerated { document.warnings.append("These captions were automatically generated and may contain recognition errors.") }
        if isTranslated { document.warnings.append("These captions are a translated track.") }
        if usable.count != segments.count { document.warnings.append("Empty or invalid caption segments were omitted.") }
        return document
    }
}

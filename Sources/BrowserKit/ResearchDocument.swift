// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import CryptoKit

public struct ResearchTextRange: Codable, Hashable, Sendable {
    /// Offsets into ResearchDocument.body, measured in UTF-16 code units.
    public let lowerBound: Int
    public let upperBound: Int
    public init(lowerBound: Int, upperBound: Int) { self.lowerBound = lowerBound; self.upperBound = upperBound }
}
public struct ResearchLocation: Codable, Hashable, Sendable {
    public var range: ResearchTextRange
    public var headingPath: [String]
    public var pageNumber: Int?
    public var endPageNumber: Int?
    public var startTime: TimeInterval?
    public var endTime: TimeInterval?
    public var fragment: String?
}
public struct ResearchCitation: Codable, Hashable, Identifiable, Sendable {
    public let documentID: String
    public let quote: String
    public let sourceURL: URL
    public let location: ResearchLocation
    public var id: String { researchHash("\(documentID)|\(location.range.lowerBound)|\(location.range.upperBound)") }
}
public struct ResearchHTTPMetadata: Codable, Hashable, Sendable {
    public var contentType: String?
    public var etag: String?
    public var lastModified: String?
    public var cacheControl: String?
    public var validatedAt: Date
}

public struct ResearchDocument: Codable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case article, page, listing, documentation, specification, feed, pdf, text, json, csv, tsv, transcript, video, unknown
    }
    public let id: String
    public let contentHash: String
    public let requestedURL: URL
    public let url: URL
    public let title: String?
    public let author: String?
    /// Original publication-date representation, retained without guessing a timezone.
    public let published: String?
    public var publishedAt: Date? {
        guard let published else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: published) ?? ISO8601DateFormatter().date(from: published)
    }
    public let description: String?
    public let kind: Kind
    public let extractor: String
    public let feedURL: URL?
    public let warnings: [String]
    public let body: String
    public let fetchedAt: Date
    public internal(set) var http: ResearchHTTPMetadata
    public let citations: [ResearchCitation]
    private let spans: [ExtractedCitationSpan]
    private let evidenceUTF16Limit: Int

    init(extracted: ExtractedDocument, requestedURL: URL, url: URL, fetchedAt: Date, http: ResearchHTTPMetadata) {
        let hash = researchHash(extracted.body)
        self.id = researchHash(url.absoluteString + "\n" + hash); self.contentHash = hash
        self.requestedURL = requestedURL; self.url = url
        self.title = extracted.title; self.author = extracted.author; self.published = extracted.published
        self.description = extracted.description; self.kind = Kind(rawValue: extracted.kind) ?? .unknown
        self.extractor = extracted.extractor; self.feedURL = extracted.feedURL.flatMap(URL.init(string:))
        self.warnings = extracted.warnings; self.body = extracted.body; self.fetchedAt = fetchedAt; self.http = http
        self.evidenceUTF16Limit = min(extracted.evidenceUTF16Limit ?? extracted.body.utf16.count, extracted.body.utf16.count)
        var evidence = extracted
        evidence.body = (extracted.body as NSString).substring(to: self.evidenceUTF16Limit)
        self.spans = CitationIndex.spans(document: evidence)
        self.citations = CitationIndex.citations(body: evidence.body, documentID: self.id, url: url, spans: self.spans)
    }
    /// Exact, case-sensitive quotation from this snapshot. Offsets and locators
    /// refer to the stored body, not to a model-generated summary.
    public func citation(for quote: String, occurrence: Int = 0) -> ResearchCitation? {
        guard !quote.isEmpty, occurrence >= 0 else { return nil }
        let text = body as NSString
        var search = NSRange(location: 0, length: text.length)
        for index in 0...occurrence {
            let found = text.range(of: quote, options: .literal, range: search)
            guard found.location != NSNotFound, found.location + found.length <= evidenceUTF16Limit else { return nil }
            if index == occurrence {
                return CitationIndex.citation(body: body, range: found, documentID: id, url: url, spans: spans, text: text)
            }
            let end = found.location + found.length
            search = NSRange(location: end, length: text.length - end)
        }
        return nil
    }
}

struct ExtractedHeadingAnchor: Codable, Sendable {
    let title: String; let fragment: String
}
struct ExtractedCitationSpan: Codable, Sendable {
    var range: ResearchTextRange
    var headingPath: [String] = []
    var fragment: String?
    var pageNumber: Int?
    var startTime: TimeInterval?
    var endTime: TimeInterval?
}

func researchHash(_ string: String) -> String {
    SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
}

enum CitationIndex {
    static func spans(document: ExtractedDocument) -> [ExtractedCitationSpan] {
        if !document.citationSpans.isEmpty { return document.citationSpans }
        var result: [ExtractedCitationSpan] = []
        var headings: [(Int, String)] = []
        var fragment: String?
        var offset = 0, anchorCursor = 0
        var inFence = false
        for line in document.body.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inFence.toggle() }
            if !inFence {
                let level = line.prefix(while: { $0 == "#" }).count
                if (1...6).contains(level), line.dropFirst(level).first == " " {
                    var title = plainHeading(String(line.dropFirst(level + 1)))
                    fragment = nil
                    if let index = document.headingAnchors.indices.dropFirst(anchorCursor).first(where: {
                        normalized(document.headingAnchors[$0].title) == normalized(title)
                    }) {
                        let anchor = document.headingAnchors[index]
                        fragment = anchor.fragment; title = anchor.title; anchorCursor = index + 1
                    }
                    headings.removeAll { $0.0 >= level }; headings.append((level, title))
                }
            }
            if !line.isEmpty {
                result.append(ExtractedCitationSpan(range: .init(lowerBound: offset, upperBound: offset + line.utf16.count),
                                                   headingPath: headings.map(\.1), fragment: fragment))
            }
            offset += line.utf16.count + 1
        }
        return result
    }
    static func plainHeading(_ text: String) -> String {
        text.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]*\)"#, with: "$1 ", options: .regularExpression)
            .replacingOccurrences(of: #"[\\`*]"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    static func normalized(_ text: String) -> String { plainHeading(text).lowercased() }
    static func citations(body: String, documentID: String, url: URL, spans: [ExtractedCitationSpan]) -> [ResearchCitation] {
        // Paragraphs give useful evidence units without duplicating every line
        // of a long specification as a separate citation.
        var offset = 0
        let text = body as NSString
        return body.components(separatedBy: "\n\n").compactMap { block in
            defer { offset += block.utf16.count + 2 }
            guard !block.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !block.hasPrefix("[Content truncated at") else { return nil }
            return citation(body: body, range: NSRange(location: offset, length: block.utf16.count), documentID: documentID, url: url, spans: spans, text: text)
        }
    }
    static func citation(body: String, range: NSRange, documentID: String, url: URL, spans: [ExtractedCitationSpan], text: NSString? = nil) -> ResearchCitation? {
        let text = text ?? (body as NSString)
        guard range.location >= 0, range.location <= text.length, range.length > 0, range.length <= text.length - range.location else { return nil }
        let lower = range.location, upper = lower + range.length
        func boundary(_ predicate: (ExtractedCitationSpan) -> Bool) -> Int {
            var low = 0, high = spans.count
            while low < high { let mid = (low + high) / 2; if predicate(spans[mid]) { high = mid } else { low = mid + 1 } }
            return low
        }
        let firstIndex = boundary { $0.range.upperBound > lower }
        let endIndex = boundary { $0.range.lowerBound >= upper }
        let first = firstIndex < endIndex ? spans[firstIndex] : nil
        let last = firstIndex < endIndex ? spans[endIndex - 1] : nil
        let location = ResearchLocation(range: .init(lowerBound: lower, upperBound: upper),
            headingPath: first?.headingPath ?? [], pageNumber: first?.pageNumber,
            endPageNumber: last?.pageNumber, startTime: first?.startTime, endTime: last?.endTime,
            fragment: first?.fragment)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let page = location.pageNumber { components?.fragment = "page=\(page)" }
        else if let start = location.startTime {
            let items = (components?.queryItems ?? []).filter { $0.name != "t" }
            components?.queryItems = items + [.init(name: "t", value: "\(Int(start))s")]
        } else if let fragment = location.fragment { components?.fragment = fragment }
        return ResearchCitation(documentID: documentID, quote: text.substring(with: range), sourceURL: components?.url ?? url, location: location)
    }
}

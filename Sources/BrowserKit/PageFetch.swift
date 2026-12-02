// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  PageFetch.swift
//  BrowserKit
//
//  Public facade over PageReader for hosts and tools that just want the
//  extracted document for a URL (the app's search loop uses PageReader
//  internally; this is the same cache and pipeline).
//

import Foundation

public enum PageFetch {
    public struct Result: Sendable {
        public var text: String
        public var finalURL: URL
        public var wasCached: Bool
        public var document: ResearchDocument
        public var title: String? { document.title }
        public var author: String? { document.author }
        public var publishedAt: Date? { document.publishedAt }
        public var kind: ResearchDocument.Kind { document.kind }
        init(page: PageReader.Page, wasCached: Bool) {
            text = page.text; finalURL = page.finalURL; self.wasCached = wasCached; document = page.document
        }
    }

    public static func fetch(_ url: URL, transcriptProvider: (any YouTubeTranscriptProvider)? = nil, options: ResearchOptions = .init()) async throws -> Result {
        let reader = transcriptProvider == nil && options == ResearchOptions() ? PageReader.shared : PageReader(transcriptProvider: transcriptProvider, options: options)
        let (page, cached) = try await reader.page(for: url)
        return Result(page: page, wasCached: cached)
    }
}

/// A PageReader with its own transport — used to run the pipeline over a
/// cassette (record or replay) instead of the shared live session.
public final class PageSession: Sendable {
    private let reader: PageReader

    public init(transport: any HTTPTransport = URLSessionTransport.shared, transcriptProvider: (any YouTubeTranscriptProvider)? = nil, options: ResearchOptions = .init()) {
        reader = PageReader(transport: transport, transcriptProvider: transcriptProvider, options: options)
    }

    init(transport: any HTTPTransport, transcriptProvider: (any YouTubeTranscriptProvider)?, options: ResearchOptions, sharedLimiter: ResearchLimiter) {
        reader = PageReader(transport: transport, transcriptProvider: transcriptProvider, options: options, limiter: sharedLimiter)
    }

    public convenience init(cassetteDirectory: URL, mode: CassetteMode) {
        self.init(transport: CassetteTransport(directory: cassetteDirectory, mode: mode))
    }

    public func clearCache() async { await reader.clearCache() }
    public func cacheDiagnostics() async -> [String] { await reader.cacheDiagnostics() }

    public func fetch(_ url: URL) async throws -> PageFetch.Result {
        let (page, cached) = try await reader.page(for: url)
        return PageFetch.Result(page: page, wasCached: cached)
    }
}

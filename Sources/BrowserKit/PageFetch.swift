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
    }

    public static func fetch(_ url: URL, transcriptProvider: (any YouTubeTranscriptProvider)? = nil) async throws -> Result {
        let reader = transcriptProvider == nil ? PageReader.shared : PageReader(transcriptProvider: transcriptProvider)
        let (page, cached) = try await reader.page(for: url)
        return Result(text: page.text, finalURL: page.finalURL, wasCached: cached)
    }
}

/// A PageReader with its own transport — used to run the pipeline over a
/// cassette (record or replay) instead of the shared live session.
public final class PageSession: Sendable {
    private let reader: PageReader

    public init(transport: any HTTPTransport = URLSessionTransport.shared, transcriptProvider: (any YouTubeTranscriptProvider)? = nil) {
        reader = PageReader(transport: transport, transcriptProvider: transcriptProvider)
    }

    public convenience init(cassetteDirectory: URL, mode: CassetteMode) {
        self.init(transport: CassetteTransport(directory: cassetteDirectory, mode: mode))
    }

    public func fetch(_ url: URL) async throws -> PageFetch.Result {
        let (page, cached) = try await reader.page(for: url)
        return PageFetch.Result(text: page.text, finalURL: page.finalURL, wasCached: cached)
    }
}

// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
//
//  HTTPTransport.swift
//  BrowserKit
//
//  The HTTP seam (spec §5.7): PageReader fetches through this protocol, so a
//  cassette layer can record live responses and replay them byte-identically
//  offline. Extraction over a cassette is fully deterministic — the property
//  the eval harness needs to be a CI gate instead of a live-network probe.
//

import Foundation

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

/// Live transport — the session configuration PageReader has always used.
public struct URLSessionTransport: HTTPTransport {
    public static let shared = URLSessionTransport()

    let session: URLSession

    public init(session: URLSession) { self.session = session }

    public init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 25
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = false
        configuration.urlCache = URLCache(memoryCapacity: 8 << 20, diskCapacity: 32 << 20)
        session = URLSession(configuration: configuration)
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await session.data(for: request)
    }
}

public enum CassetteMode: Sendable {
    /// Fetch live through the wrapped transport and write a cassette file.
    case record
    /// Serve exclusively from cassette files; a missing entry is an error.
    case replay
}

/// File-per-request recorder/replayer. Keyed on method + URL; the stored
/// response carries the post-redirect final URL, status, headers, and body,
/// so replay reproduces exactly what the live fetch resolved to.
public struct CassetteTransport: HTTPTransport {
    public enum CassetteError: LocalizedError {
        case missing(String)

        public var errorDescription: String? {
            if case .missing(let url) = self {
                return "No cassette recorded for \(url)."
            }
            return nil
        }
    }

    struct Entry: Codable {
        var requestURL: String
        var finalURL: String
        var status: Int
        var headers: [String: String]
        var bodyBase64: String
    }

    public let directory: URL
    public let mode: CassetteMode
    let wrapped: any HTTPTransport

    public init(directory: URL, mode: CassetteMode, wrapping: any HTTPTransport = URLSessionTransport.shared) {
        self.directory = directory
        self.mode = mode
        self.wrapped = wrapping
    }

    /// Stable filename for a request: method + URL, FNV-1a hashed twice with
    /// different bases to get 128 bits without pulling in CryptoKit.
    static func key(for request: URLRequest) -> String {
        let identity = "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "")"
        func fnv(_ s: String, seed: UInt64) -> UInt64 {
            var hash = seed
            for byte in s.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            return hash
        }
        let a = fnv(identity, seed: 0xcbf29ce484222325)
        let b = fnv(identity, seed: 0x9e3779b97f4a7c15)
        return String(format: "%016llx%016llx", a, b)
    }

    func fileURL(for request: URLRequest) -> URL {
        directory.appendingPathComponent(Self.key(for: request) + ".json")
    }

    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let file = fileURL(for: request)
        switch mode {
        case .replay:
            guard let data = try? Data(contentsOf: file) else {
                throw CassetteError.missing(request.url?.absoluteString ?? "?")
            }
            let entry = try JSONDecoder().decode(Entry.self, from: data)
            let body = Data(base64Encoded: entry.bodyBase64) ?? Data()
            let response = HTTPURLResponse(
                url: URL(string: entry.finalURL) ?? request.url!,
                statusCode: entry.status,
                httpVersion: "HTTP/1.1",
                headerFields: entry.headers
            )!
            return (body, response)

        case .record:
            let (body, response) = try await wrapped.data(for: request)
            if let http = response as? HTTPURLResponse {
                var headers: [String: String] = [:]
                for (name, value) in http.allHeaderFields {
                    if let name = name as? String, let value = value as? String {
                        // Stored bodies are already decompressed by URLSession.
                        if name.lowercased() == "content-encoding" { continue }
                        headers[name] = value
                    }
                }
                let entry = Entry(
                    requestURL: request.url?.absoluteString ?? "",
                    finalURL: (http.url ?? request.url!).absoluteString,
                    status: http.statusCode,
                    headers: headers,
                    bodyBase64: body.base64EncodedString()
                )
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                if let encoded = try? JSONEncoder().encode(entry) {
                    try? encoded.write(to: file)
                }
            }
            return (body, response)
        }
    }
}

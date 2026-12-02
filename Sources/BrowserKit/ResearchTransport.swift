// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Custom transports can implement this to enforce the byte limit while
/// downloading. The standard URLSession transport streams and enforces it.
public protocol BoundedHTTPTransport: HTTPTransport {
    func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse)
}

struct ResearchTransport: HTTPTransport {
    let wrapped: any HTTPTransport
    let options: ResearchOptions
    let limiter: ResearchLimiter
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try options.validate()
        return try await researchDeadline(options.requestTimeout) {
            try await limiter.run(host: request.url?.host?.lowercased() ?? "") {
                var request = request
                request.timeoutInterval = min(request.timeoutInterval, options.requestTimeout)
                // This layer owns freshness and conditional requests. Avoid
                // URLCache hiding 304 responses or extending a disk snapshot's TTL.
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let result: (Data, URLResponse)
                if let bounded = wrapped as? any BoundedHTTPTransport {
                    result = try await bounded.data(for: request, maximumBytes: options.maximumDownloadBytes)
                } else { result = try await wrapped.data(for: request) }
                try Task.checkCancellation()
                guard result.0.count <= options.maximumDownloadBytes else { throw ResearchError.downloadLimitExceeded(options.maximumDownloadBytes) }
                return result
            }
        }
    }
}

extension URLSessionTransport: BoundedHTTPTransport {
    public func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode
        let hasNoBody = request.httpMethod == "HEAD" || status == 304 || status == 204
        guard hasNoBody || response.expectedContentLength <= Int64(maximumBytes) else { throw ResearchError.downloadLimitExceeded(maximumBytes) }
        var data = Data(), buffer = [UInt8]()
        buffer.reserveCapacity(8192)
        for try await byte in bytes {
            guard data.count + buffer.count < maximumBytes else { throw ResearchError.downloadLimitExceeded(maximumBytes) }
            buffer.append(byte)
            if buffer.count == 8192 {
                try Task.checkCancellation(); data.append(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
            }
        }
        data.append(contentsOf: buffer)
        try Task.checkCancellation()
        return (data, response)
    }
}

extension CassetteTransport: BoundedHTTPTransport {
    public func data(for request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        if mode == .record, let bounded = wrapped as? any BoundedHTTPTransport {
            // Record only successfully bounded responses, using the existing
            // recorder so cassette filenames/format remain compatible.
            let limited = LimitTransport(wrapped: bounded, maximumBytes: maximumBytes)
            return try await CassetteTransport(directory: directory, mode: .record, wrapping: limited).data(for: request)
        }
        let result = try await data(for: request)
        guard result.0.count <= maximumBytes else { throw ResearchError.downloadLimitExceeded(maximumBytes) }
        return result
    }
    private struct LimitTransport: HTTPTransport {
        let wrapped: any BoundedHTTPTransport; let maximumBytes: Int
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            try await wrapped.data(for: request, maximumBytes: maximumBytes)
        }
    }
}

enum ResearchRequestContext {
    @TaskLocal static var maximumBytes = 8_000_000
    @TaskLocal static var timeout: TimeInterval = 12
}

actor ResearchCachePolicy {
    private(set) var mayStore = true
    private(set) var expiresAt: Date?
    let lifetime: TimeInterval
    init(lifetime: TimeInterval) { self.lifetime = lifetime }
    func observe(_ response: URLResponse) {
        guard let http = response as? HTTPURLResponse else { return }
        let metadata = ResearchHTTPMetadata.from(http, at: Date())
        if !metadata.mayStore { mayStore = false }
        let expiry = metadata.expires(lifetime: lifetime, age: Double(http.value(forHTTPHeaderField: "Age") ?? "") ?? 0)
        expiresAt = min(expiresAt ?? .distantFuture, expiry)
    }
}
struct CachePolicyTransport: HTTPTransport {
    let wrapped: any HTTPTransport
    let policy: ResearchCachePolicy
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let result = try await wrapped.data(for: request)
        await policy.observe(result.1)
        return result
    }
}

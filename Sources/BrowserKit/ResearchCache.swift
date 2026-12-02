// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

actor ResearchDiskCache {
    private let directory: URL
    private let maximumBytes: Int
    private let namespace: String
    private(set) var diagnostics: [String] = []
    init(directory: URL, maximumBytes: Int, namespace: String) { self.directory = directory; self.maximumBytes = maximumBytes; self.namespace = namespace }
    private struct Record: Codable { let version: Int; let key: String; let page: PageReader.Page }
    private func file(_ key: String) -> URL { directory.appendingPathComponent("webresearch-" + researchHash(key) + ".json") }
    func load(_ key: String) -> PageReader.Page? {
        let path = file(key)
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        do {
            let size = (try path.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0
            guard size <= maximumBytes else { try? FileManager.default.removeItem(at: path); return nil }
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: path))
            guard record.version == 1, record.key == key else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return record.page
        } catch { note(error); try? FileManager.default.removeItem(at: path); return nil }
    }
    func store(_ page: PageReader.Page, key: String) {
        guard page.cacheable else { remove(key); return }
        do {
            let data = try JSONEncoder().encode(Record(version: 1, key: key, page: page))
            guard data.count <= maximumBytes else { remove(key); return }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(key), options: .atomic)
            let files = try managedFiles().map { url -> (URL, Int, Date) in
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.2 < $1.2 }
            var bytes = files.reduce(0) { $0 + $1.1 }
            for item in files where bytes > maximumBytes { try FileManager.default.removeItem(at: item.0); bytes -= item.1 }
        } catch { note(error) }
    }
    func remove(_ key: String) { try? FileManager.default.removeItem(at: file(key)) }
    func clear() {
        do {
            for url in try managedFiles() {
                if let record = try? JSONDecoder().decode(Record.self, from: Data(contentsOf: url)),
                   record.key.hasPrefix("v2|" + researchHash(namespace) + "|") {
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
        catch { note(error) }
    }
    private func managedFiles() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("webresearch-") && $0.pathExtension == "json" }
    }
    private func note(_ error: Error) { diagnostics = Array((diagnostics + [error.localizedDescription]).suffix(10)) }
}

extension ResearchHTTPMetadata {
    var mayStore: Bool { !directives.contains("no-store") && !directives.contains("vary-star") }
    private var directives: [String] { (cacheControl ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    func expires(lifetime: TimeInterval, age: TimeInterval = 0) -> Date {
        if directives.contains("no-cache") || directives.contains("no-store") { return validatedAt }
        let maxAge = directives.first(where: { $0.hasPrefix("max-age=") }).flatMap { value -> Double? in
            guard let seconds = Double(value.dropFirst(8).trimmingCharacters(in: CharacterSet(charactersIn: "\""))), seconds.isFinite, seconds >= 0 else { return nil }
            return seconds
        }
        return validatedAt.addingTimeInterval(max(0, min(lifetime, (maxAge ?? lifetime) - (age.isFinite ? max(0, age) : 0))))
    }
    static func from(_ response: HTTPURLResponse?, at date: Date, previous: Self? = nil) -> Self {
        Self(contentType: response?.value(forHTTPHeaderField: "Content-Type") ?? previous?.contentType,
             etag: response?.value(forHTTPHeaderField: "ETag") ?? previous?.etag,
             lastModified: response?.value(forHTTPHeaderField: "Last-Modified") ?? previous?.lastModified,
             cacheControl: response?.value(forHTTPHeaderField: "Vary")?.trimmingCharacters(in: .whitespaces) == "*" ? "no-store" : (response?.value(forHTTPHeaderField: "Cache-Control") ?? previous?.cacheControl),
             validatedAt: date)
    }
}

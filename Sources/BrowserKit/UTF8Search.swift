// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Byte-literal substring search over UTF-8.
///
/// With Foundation imported, `String.contains(_: String)` is Foundation's
/// Character-by-Character, canonical-equivalence search. On the 120-page
/// corpus, PayloadRecovery's state-global probes spent more time in it than
/// the rest of payload recovery put together. For an ASCII needle with no
/// canonically equivalent spellings, a byte match is all the probes need.
enum UTF8Search {
    static func contains(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty else { return true }
        return withBytes(haystack) { hay in
            withBytes(needle) { pin in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress else { return false }
                return memmem(hayBase, hay.count, pinBase, pin.count) != nil
            }
        }
    }

    private static func withBytes<R>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) { return result }
        return Array(string.utf8).withUnsafeBufferPointer(body)
    }
}

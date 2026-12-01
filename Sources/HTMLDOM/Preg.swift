// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

/// Small preg_* style helpers over NSRegularExpression, so ported PHP code
/// reads close to the original. Patterns are ICU syntax (no PHP delimiters);
/// pass `.caseInsensitive` where the PHP pattern had the /i flag.
public enum Preg {
    private static var cache: [String: NSRegularExpression] = [:]
    private static let lock = NSLock()

    public static func regex(_ pattern: String, _ options: NSRegularExpression.Options = []) -> NSRegularExpression? {
        let key = "\(options.rawValue):\(pattern)"
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[key] { return cached }
        guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        cache[key] = re
        return re
    }

    /// preg_match as boolean test.
    public static func match(_ pattern: String, _ subject: String,
                             _ options: NSRegularExpression.Options = []) -> Bool {
        guard let re = regex(pattern, options) else { return false }
        return re.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject)) != nil
    }

    /// preg_match capturing groups: index 0 is the whole match. Unmatched
    /// optional groups come back as "".
    public static func firstMatch(_ pattern: String, _ subject: String,
                                  _ options: NSRegularExpression.Options = []) -> [String]? {
        guard let re = regex(pattern, options),
              let m = re.firstMatch(in: subject, range: NSRange(subject.startIndex..., in: subject))
        else { return nil }
        return (0..<m.numberOfRanges).map { i in
            guard let r = Range(m.range(at: i), in: subject) else { return "" }
            return String(subject[r])
        }
    }

    /// preg_match_all: array of group arrays, one per match.
    public static func matchAll(_ pattern: String, _ subject: String,
                                _ options: NSRegularExpression.Options = []) -> [[String]] {
        guard let re = regex(pattern, options) else { return [] }
        let matches = re.matches(in: subject, range: NSRange(subject.startIndex..., in: subject))
        return matches.map { m in
            (0..<m.numberOfRanges).map { i in
                guard let r = Range(m.range(at: i), in: subject) else { return "" }
                return String(subject[r])
            }
        }
    }

    /// preg_replace. Template uses $1, $2 for backreferences.
    public static func replace(_ pattern: String, _ template: String, _ subject: String,
                               _ options: NSRegularExpression.Options = []) -> String {
        guard let re = regex(pattern, options) else { return subject }
        return re.stringByReplacingMatches(in: subject,
                                           range: NSRange(subject.startIndex..., in: subject),
                                           withTemplate: template)
    }

    /// preg_replace_callback.
    public static func replace(_ pattern: String, _ subject: String,
                               _ options: NSRegularExpression.Options = [],
                               using transform: ([String]) -> String) -> String {
        guard let re = regex(pattern, options) else { return subject }
        var result = ""
        var lastEnd = subject.startIndex
        let matches = re.matches(in: subject, range: NSRange(subject.startIndex..., in: subject))
        for m in matches {
            guard let whole = Range(m.range, in: subject) else { continue }
            let groups: [String] = (0..<m.numberOfRanges).map { i in
                guard let r = Range(m.range(at: i), in: subject) else { return "" }
                return String(subject[r])
            }
            result += subject[lastEnd..<whole.lowerBound]
            result += transform(groups)
            lastEnd = whole.upperBound
        }
        result += subject[lastEnd...]
        return result
    }

    /// preg_split (no flags; empty pieces kept, like PHP default).
    public static func split(_ pattern: String, _ subject: String,
                             _ options: NSRegularExpression.Options = []) -> [String] {
        guard let re = regex(pattern, options) else { return [subject] }
        var pieces: [String] = []
        var lastEnd = subject.startIndex
        let matches = re.matches(in: subject, range: NSRange(subject.startIndex..., in: subject))
        for m in matches {
            guard let r = Range(m.range, in: subject), !r.isEmpty else { continue }
            pieces.append(String(subject[lastEnd..<r.lowerBound]))
            lastEnd = r.upperBound
        }
        pieces.append(String(subject[lastEnd...]))
        return pieces
    }
}

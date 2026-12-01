// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation

extension String {
    /// Decode HTML entities (named and numeric), equivalent to PHP's
    /// html_entity_decode with ENT_QUOTES. Uses libxml's full entity table by
    /// round-tripping through the HTML parser; raw `<` are preserved.
    public func decodingHTMLEntities() -> String {
        guard contains("&") else { return self }
        // Protect raw markup characters so the mini-parse below treats the
        // whole string as one text node.
        let protected = replacingOccurrences(of: "<", with: "\u{0001}")
        let doc = HTMLDocument.parse(html: "<html><body><div>\(protected)</div></body></html>")
        guard let div = doc.getElementsByTagName("div").first else { return self }
        return div.textContent.replacingOccurrences(of: "\u{0001}", with: "<")
    }

    /// Escape the five XML special characters, like PHP htmlspecialchars(ENT_QUOTES).
    public func escapingHTMLSpecialChars() -> String {
        var s = replacingOccurrences(of: "&", with: "&amp;")
        s = s.replacingOccurrences(of: "<", with: "&lt;")
        s = s.replacingOccurrences(of: ">", with: "&gt;")
        s = s.replacingOccurrences(of: "\"", with: "&quot;")
        s = s.replacingOccurrences(of: "'", with: "&#039;")
        return s
    }
}

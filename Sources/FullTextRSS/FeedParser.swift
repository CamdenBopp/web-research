// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Camden Bopp
import Foundation
import HTMLDOM

// Compact RSS 2.0 / RSS 1.0 (RDF) / Atom 1.0 parser built on Foundation's
// XMLParser. Replaces SimplePie for the subset of its API that
// makefulltextfeed.php actually consumes (get_title, get_permalink,
// get_description, get_date, get_authors, get_item_tags('','guid'),
// get_enclosures, get_link, get_language, get_image_url).
//
// PORT NOTE: this is a pragmatic clean implementation, not a port of
// SimplePie (~30k lines). Sanitization is intentionally absent, matching
// the PHP app which plugs in DisableSimplePieSanitize.

public struct ParsedFeedItem {
    public var title: String?
    public var permalink: String?        // <link> / atom link rel=alternate; falls back to guid isPermaLink
    public var descriptionHTML: String?  // <description> / atom <summary>
    public var contentHTML: String?      // <content:encoded> / atom <content>
    public var date: Date?               // pubDate (RFC 822) / dc:date, atom published/updated (ISO 8601)
    public var author: String?           // author / dc:creator / atom author>name
    public var guid: String?
    public var enclosures: [(url: String, type: String?)] = []

    public init() {}
}

public struct ParsedFeed {
    public var title: String?
    public var descriptionText: String?
    public var link: String?
    public var language: String?
    public var items: [ParsedFeedItem] = []
    public var isAtom: Bool = false

    public init() {}
}

public enum FeedParserError: Error, CustomStringConvertible {
    /// The document is well-formed XML (or at least starts as such) but its
    /// root element is not rss / rdf:RDF / feed.
    case notAFeed
    /// The data could not be parsed as XML at all.
    case xmlError(String)

    public var description: String {
        switch self {
        case .notAFeed: return "Document is not an RSS or Atom feed"
        case .xmlError(let msg): return "XML parse error: \(msg)"
        }
    }
}

public enum FeedParser {

    /// Parse feed data into a ParsedFeed. Throws on non-feed XML.
    ///
    /// PORT NOTE: like SimplePie with force_feed(true), we are tolerant of
    /// mid-document XML errors — if the root element was recognised as a feed
    /// and we managed to extract anything, the partial result is returned
    /// rather than throwing.
    public static func parse(data: Data) throws -> ParsedFeed {
        let cleaned = preprocess(data)
        let parser = XMLParser(data: cleaned)
        parser.shouldProcessNamespaces = true
        let delegate = FeedXMLDelegate()
        parser.delegate = delegate
        let ok = parser.parse()

        switch delegate.rootKind {
        case .unknown:
            // Root element never seen: not XML at all (or empty input).
            throw FeedParserError.xmlError(
                parser.parserError?.localizedDescription ?? "no XML root element found")
        case .invalid:
            throw FeedParserError.notAFeed
        case .feed:
            if !ok && delegate.feed.items.isEmpty && delegate.feed.title == nil {
                throw FeedParserError.xmlError(
                    parser.parserError?.localizedDescription ?? "malformed feed XML")
            }
            return delegate.feed
        }
    }

    /// Cheap check used to decide whether fetched content should be treated
    /// as a feed. Mirrors the PHP app's willingness to accept feeds served
    /// with a text/html content type (SimplePie force_feed).
    public static func looksLikeFeed(contentType: String?, data: Data) -> Bool {
        if let ct = contentType {
            let mime = (ct.split(separator: ";", maxSplits: 1).first ?? "")
                .trimmingCharacters(in: .whitespaces).lowercased()
            switch mime {
            case "application/rss+xml", "application/atom+xml",
                 "application/rdf+xml", "application/x-rss+xml":
                return true
            default:
                break // fall through to content sniffing
            }
        }
        guard let root = sniffRootElement(data) else { return false }
        return root == "rss" || root == "feed" || root == "rdf"
    }

    /// Feed autodiscovery: find <link rel="alternate" type="application/rss+xml|atom+xml">
    /// in an HTML document, resolved against baseURL. Returns the first such
    /// link in document order.
    public static func discoverFeedURL(inHTML html: String, baseURL: URL) -> URL? {
        let doc = HTMLDocument.parse(html: html, url: baseURL.absoluteString)
        let xpath = XPath(document: doc)
        for node in xpath.query("//link[@rel and @href]") {
            guard let element = node as? HTMLDOM.XMLElement else { continue }
            let rel = element.getAttribute("rel").lowercased()
            // rel is a space-separated token list; require "alternate"
            guard rel.split(separator: " ").contains("alternate") else { continue }
            let type = (element.getAttribute("type")
                .split(separator: ";", maxSplits: 1).first ?? "")
                .trimmingCharacters(in: .whitespaces).lowercased()
            guard type == "application/rss+xml" || type == "application/atom+xml" else { continue }
            let href = element.getAttribute("href").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !href.isEmpty else { continue }
            if let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
               let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                return url
            }
        }
        return nil
    }

    // MARK: - Internals

    /// Strip a UTF-8 BOM and any leading whitespace before the first '<'
    /// (both are common in real-world feeds and trip up XMLParser).
    static func preprocess(_ data: Data) -> Data {
        var d = data
        if d.count >= 3, d[d.startIndex] == 0xEF, d[d.startIndex + 1] == 0xBB, d[d.startIndex + 2] == 0xBF {
            d = d.dropFirst(3)
        }
        // Leave UTF-16/32 BOMs alone; libxml (behind XMLParser) autodetects them.
        if d.first == 0xFF || d.first == 0xFE || d.first == 0x00 { return Data(d) }
        while let first = d.first, first == 0x20 || first == 0x09 || first == 0x0D || first == 0x0A {
            d = d.dropFirst()
        }
        return Data(d)
    }

    /// Return the (lowercased, prefix-stripped) name of the first real
    /// element in the document, skipping the XML declaration, comments,
    /// doctype and processing instructions. nil if none found.
    static func sniffRootElement(_ data: Data) -> String? {
        let prefix = preprocess(data).prefix(4096)
        var s = Substring(String(decoding: prefix, as: UTF8.self))
        while true {
            s = s.drop(while: { $0.isWhitespace })
            guard s.first == "<" else { return nil }
            if s.hasPrefix("<?") {
                guard let end = s.range(of: "?>") else { return nil }
                s = s[end.upperBound...]
            } else if s.hasPrefix("<!--") {
                guard let end = s.range(of: "-->") else { return nil }
                s = s[end.upperBound...]
            } else if s.hasPrefix("<!") {
                guard let end = s.firstIndex(of: ">") else { return nil }
                s = s[s.index(after: end)...]
            } else {
                var name = s.dropFirst().prefix(while: {
                    !$0.isWhitespace && $0 != ">" && $0 != "/" && $0 != "<"
                }).lowercased()
                if let colon = name.firstIndex(of: ":") {
                    name = String(name[name.index(after: colon)...])
                }
                return name.isEmpty ? nil : name
            }
        }
    }
}

// MARK: - Shared date parsing

/// Tolerant feed date parsing: RFC 822 (pubDate) and ISO 8601 / W3C-DTF
/// (dc:date, atom published/updated). Also used by FeedItem.setDate as an
/// approximate strtotime().
enum FeedDates {
    private static func rfc822Formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = format
        return f
    }

    // DateFormatter is documented thread-safe on modern Apple platforms.
    private static let rfc822Formats: [DateFormatter] = [
        "EEE, d MMM yyyy HH:mm:ss zzz",
        "EEE, d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yyyy HH:mm zzz",
        "EEE, d MMM yyyy HH:mm Z",
        "d MMM yyyy HH:mm:ss zzz",
        "d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yy HH:mm:ss Z",
        "EEE, d MMM yy HH:mm:ss zzz",
        "EEE, d MMM yyyy HH:mm:ss", // no zone: assume GMT
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd",
    ].map(rfc822Formatter)

    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let iso8601Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parse(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let d = iso8601.date(from: s) { return d }
        if let d = iso8601Fractional.date(from: s) { return d }
        // ISO 8601 without timezone designator, e.g. "2024-01-02T03:04:05"
        if s.count >= 19, s[s.index(s.startIndex, offsetBy: 10)] == "T" {
            if let d = iso8601.date(from: s + "Z") { return d }
        }
        for f in rfc822Formats {
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}

// MARK: - XMLParser delegate

private final class FeedXMLDelegate: NSObject, XMLParserDelegate {
    enum RootKind {
        case unknown          // no root element seen yet
        case invalid          // root seen, not a feed
        case feed             // recognised feed root
    }

    enum Format { case rss2, rss1, atom }

    // Namespace URIs
    static let nsRSS1 = "http://purl.org/rss/1.0/"
    static let nsRDF = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"
    static let nsAtom10 = "http://www.w3.org/2005/Atom"
    static let nsAtom03 = "http://purl.org/atom/ns#"
    static let nsContent = "http://purl.org/rss/1.0/modules/content/"
    static let nsDC10 = "http://purl.org/dc/elements/1.0/"
    static let nsDC11 = "http://purl.org/dc/elements/1.1/"

    var rootKind: RootKind = .unknown
    var format: Format = .rss2
    var feed = ParsedFeed()

    private var path: [(name: String, ns: String)] = []
    private var text = ""

    private var currentItem: ParsedFeedItem?
    private var itemDepth = 0                 // path.count at which the item element sits
    private var itemPrimaryDate: Date?        // pubDate / atom published
    private var itemSecondaryDate: Date?      // dc:date / atom updated
    private var guidIsPermaLink = true
    private var rdfAbout: String?

    // Atom type="xhtml" capture
    private enum CaptureTarget { case content, summary }
    private var captureTarget: CaptureTarget?
    private var captureDepth = 0
    private var captured = ""

    private func isAtomNS(_ ns: String) -> Bool {
        ns == Self.nsAtom10 || ns == Self.nsAtom03
    }

    private func isDCNS(_ ns: String) -> Bool {
        ns == Self.nsDC11 || ns == Self.nsDC10
    }

    private var inItem: Bool { currentItem != nil }

    // MARK: Start element

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let ns = namespaceURI ?? ""

        if captureTarget != nil {
            // Reconstruct embedded XHTML markup verbatim (minus xmlns
            // declarations, which XMLParser consumes).
            var tag = "<" + (qName ?? elementName)
            for (k, v) in attributeDict {
                tag += " \(k)=\"\(escapeXMLAttr(v))\""
            }
            tag += ">"
            captured += tag
            path.append((elementName, ns))
            return
        }

        path.append((elementName, ns))
        text = ""

        // Root element
        if path.count == 1 {
            switch elementName.lowercased() {
            case "rss":
                rootKind = .feed; format = .rss2
            case "rdf" where ns == Self.nsRDF || ns.isEmpty:
                rootKind = .feed; format = .rss1
            case "feed" where isAtomNS(ns) || ns.isEmpty:
                rootKind = .feed; format = .atom
                feed.isAtom = true
                if let lang = attributeDict["xml:lang"], !lang.isEmpty {
                    feed.language = lang
                }
            default:
                rootKind = .invalid
                parser.abortParsing()
            }
            return
        }

        // Item boundary
        if !inItem {
            switch format {
            case .rss2:
                if elementName == "item", ns.isEmpty || ns == Self.nsRSS1 {
                    startItem(attributeDict)
                    return
                }
            case .rss1:
                if elementName == "item", ns == Self.nsRSS1 || ns.isEmpty {
                    startItem(attributeDict)
                    return
                }
            case .atom:
                if elementName == "entry", isAtomNS(ns) || ns.isEmpty {
                    startItem(attributeDict)
                    return
                }
            }
        }

        // Attribute-carried values
        if inItem {
            if elementName == "guid", ns.isEmpty {
                // Absent isPermaLink defaults to "true" per RSS 2.0.
                guidIsPermaLink = (attributeDict["isPermaLink"] ?? "true").lowercased() == "true"
            } else if elementName == "enclosure", ns.isEmpty {
                if let url = attributeDict["url"], !url.isEmpty {
                    currentItem?.enclosures.append((url: url, type: attributeDict["type"]))
                }
            } else if elementName == "link", isAtomNS(ns) {
                let rel = attributeDict["rel"] ?? "alternate"
                let href = attributeDict["href"] ?? ""
                if !href.isEmpty {
                    if rel == "alternate", currentItem?.permalink == nil {
                        currentItem?.permalink = href
                    } else if rel == "enclosure" {
                        currentItem?.enclosures.append((url: href, type: attributeDict["type"]))
                    }
                }
            } else if elementName == "content" || elementName == "summary", isAtomNS(ns) {
                if attributeDict["type"]?.lowercased() == "xhtml" {
                    captureTarget = elementName == "content" ? .content : .summary
                    captureDepth = path.count
                    captured = ""
                }
            }
        } else {
            if elementName == "link", isAtomNS(ns), format == .atom, path.count == 2 {
                let rel = attributeDict["rel"] ?? "alternate"
                if rel == "alternate", let href = attributeDict["href"], !href.isEmpty, feed.link == nil {
                    feed.link = href
                }
            }
        }
    }

    private func startItem(_ attributes: [String: String]) {
        currentItem = ParsedFeedItem()
        itemDepth = path.count
        itemPrimaryDate = nil
        itemSecondaryDate = nil
        guidIsPermaLink = true
        rdfAbout = attributes["rdf:about"] ?? attributes["about"]
        text = ""
    }

    // MARK: Characters

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if captureTarget != nil {
            captured += escapeXMLText(string)
        } else {
            text += string
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        let s = String(data: CDATABlock, encoding: .utf8) ?? String(decoding: CDATABlock, as: UTF8.self)
        if captureTarget != nil {
            captured += escapeXMLText(s)
        } else {
            text += s
        }
    }

    // MARK: End element

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let ns = namespaceURI ?? ""
        defer { path.removeLast(); text = "" }

        if let target = captureTarget {
            if path.count == captureDepth {
                // End of the atom content/summary element itself.
                let html = unwrapXHTMLDiv(captured)
                switch target {
                case .content: currentItem?.contentHTML = html
                case .summary: currentItem?.descriptionHTML = html
                }
                captureTarget = nil
                captured = ""
            } else {
                captured += "</\(qName ?? elementName)>"
            }
            return
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if inItem {
            // End of the item element?
            if path.count == itemDepth {
                finishItem()
                return
            }
            // Only handle direct children of item plus atom author>name.
            let directChild = path.count == itemDepth + 1
            switch (elementName, true) {
            case ("title", _) where directChild && (ns.isEmpty || ns == Self.nsRSS1 || isAtomNS(ns)):
                if !trimmed.isEmpty { currentItem?.title = trimmed.decodingHTMLEntities() }
            case ("link", _) where directChild && (ns.isEmpty || ns == Self.nsRSS1):
                if !trimmed.isEmpty, currentItem?.permalink == nil { currentItem?.permalink = trimmed }
            case ("guid", _) where directChild && ns.isEmpty:
                if !trimmed.isEmpty { currentItem?.guid = trimmed }
            case ("id", _) where directChild && isAtomNS(ns):
                if !trimmed.isEmpty { currentItem?.guid = trimmed }
            case ("description", _) where directChild && (ns.isEmpty || ns == Self.nsRSS1):
                if !trimmed.isEmpty { currentItem?.descriptionHTML = trimmed }
            case ("summary", _) where directChild && isAtomNS(ns):
                if !trimmed.isEmpty, currentItem?.descriptionHTML == nil {
                    currentItem?.descriptionHTML = trimmed
                }
            case ("encoded", _) where directChild && ns == Self.nsContent:
                if !trimmed.isEmpty { currentItem?.contentHTML = trimmed }
            case ("content", _) where directChild && isAtomNS(ns):
                if !trimmed.isEmpty, currentItem?.contentHTML == nil {
                    currentItem?.contentHTML = trimmed
                }
            case ("pubDate", _) where directChild && ns.isEmpty:
                if itemPrimaryDate == nil { itemPrimaryDate = FeedDates.parse(trimmed) }
            case ("published", _), ("issued", _):
                if directChild, isAtomNS(ns), itemPrimaryDate == nil {
                    itemPrimaryDate = FeedDates.parse(trimmed)
                }
            case ("date", _) where directChild && isDCNS(ns):
                if itemSecondaryDate == nil { itemSecondaryDate = FeedDates.parse(trimmed) }
            case ("updated", _), ("modified", _):
                if directChild, isAtomNS(ns), itemSecondaryDate == nil {
                    itemSecondaryDate = FeedDates.parse(trimmed)
                }
            case ("creator", _) where directChild && isDCNS(ns):
                if !trimmed.isEmpty { currentItem?.author = trimmed.decodingHTMLEntities() }
            case ("author", _) where directChild && ns.isEmpty:
                // RSS author is "email" or "email (Name)"
                if !trimmed.isEmpty, currentItem?.author == nil {
                    currentItem?.author = trimmed
                }
            case ("name", _) where isAtomNS(ns) && path.count == itemDepth + 2
                    && path[path.count - 2].name == "author":
                if !trimmed.isEmpty, currentItem?.author == nil {
                    currentItem?.author = trimmed.decodingHTMLEntities()
                }
            default:
                break
            }
            return
        }

        // Feed/channel-level elements.
        let channelLevel: Bool
        switch format {
        case .rss2, .rss1:
            channelLevel = path.count == 3 && path[1].name == "channel"
        case .atom:
            channelLevel = path.count == 2
        }
        guard channelLevel, !trimmed.isEmpty else { return }

        switch elementName {
        case "title" where feed.title == nil:
            feed.title = trimmed.decodingHTMLEntities()
        case "description" where (ns.isEmpty || ns == Self.nsRSS1) && feed.descriptionText == nil,
             "subtitle" where isAtomNS(ns) && feed.descriptionText == nil,
             "tagline" where isAtomNS(ns) && feed.descriptionText == nil:
            feed.descriptionText = trimmed
        case "link" where (ns.isEmpty || ns == Self.nsRSS1) && feed.link == nil:
            feed.link = trimmed
        case "language" where ns.isEmpty && feed.language == nil,
             "language" where isDCNS(ns) && feed.language == nil:
            feed.language = trimmed
        default:
            break
        }
    }

    private func finishItem() {
        guard var item = currentItem else { return }
        item.date = itemPrimaryDate ?? itemSecondaryDate
        if item.permalink == nil {
            if let guid = item.guid, guidIsPermaLink,
               guid.lowercased().hasPrefix("http://") || guid.lowercased().hasPrefix("https://") {
                item.permalink = guid
            } else if let about = rdfAbout, !about.isEmpty {
                item.permalink = about // RSS 1.0 rdf:about
            }
        }
        if item.guid == nil, let about = rdfAbout, !about.isEmpty {
            item.guid = about
        }
        feed.items.append(item)
        currentItem = nil
        rdfAbout = nil
    }

    // MARK: helpers

    private func escapeXMLText(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func escapeXMLAttr(_ s: String) -> String {
        escapeXMLText(s).replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Atom xhtml content is wrapped in a single <div xmlns="...">; strip it,
    /// as SimplePie does.
    private func unwrapXHTMLDiv(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("<div"),
              trimmed.lowercased().hasSuffix("</div>"),
              let open = trimmed.firstIndex(of: ">") else { return trimmed }
        let inner = trimmed[trimmed.index(after: open)..<trimmed.index(trimmed.endIndex, offsetBy: -6)]
        return inner.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

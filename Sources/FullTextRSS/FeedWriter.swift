// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

// Faithful port of FiveFilters' modified "Univarsel Feed Writer"
// (libraries/feedwriter/FeedWriter.php + FeedItem.php).
//
// The FiveFilters version generates RSS 2.0, JSON and JSONP output; RSS 1.0
// and ATOM generation were stripped upstream (the constants remain, and
// FeedItem still branches on them, so the cases are kept here too).
//
// PORT NOTES (differences from the PHP, all marked inline as well):
// - generateFeed() returns the output String instead of echoing it, and the
//   Content-Type headers the PHP emitted are exposed via `contentTypeHeader`.
// - PHP's misspelt genarateFeed() is named generateFeed() (it was already
//   spelt correctly in this fork).
// - The PHP wraps nothing in CDATA: the CDATA branch in makeNode() is
//   commented out upstream, everything goes through htmlspecialchars().
//   The `cdataEncoding` list is kept for API parity but is unused, exactly
//   like the PHP.
// - Dates are formatted in UTC; PHP's date() used the server timezone.

/// PHP: define('ATOM', -1); define('RSS1', 0); define('RSS2', 1);
///      define('JSON', 2); define('JSONP', 3);
public enum FeedFormat: Int {
    case atom = -1 // unused upstream
    case rss1 = 0  // unused upstream
    case rss2 = 1
    case json = 2
    case jsonp = 3
}

/// Element/channel content: a string, an integer (PHP setTtl stores an int,
/// which matters for JSON output), or nested tags in order.
public indirect enum FeedContent: ExpressibleByStringLiteral {
    case text(String)
    case number(Int)
    case nested([(name: String, content: FeedContent)])

    public init(stringLiteral value: String) { self = .text(value) }

    /// PHP falsiness of $tagContent (used by JSON makeNode).
    var isPHPFalsy: Bool {
        switch self {
        case .text(let s): return s.isEmpty || s == "0"
        case .number(let n): return n == 0
        case .nested(let children): return children.isEmpty
        }
    }
}

/// One stored element instance: name, content, optional ordered attributes.
public struct FeedElementInstance {
    public var name: String
    public var content: FeedContent?
    public var attributes: [(name: String, value: String)]?

    public init(name: String, content: FeedContent?, attributes: [(name: String, value: String)]? = nil) {
        self.name = name
        self.content = content
        self.attributes = attributes
    }
}

// MARK: - FeedItem

public final class FeedItem {
    /// Collection of feed elements, keyed by element name, in insertion
    /// order (PHP assoc array of arrays).
    private var elements: [(name: String, instances: [FeedElementInstance])] = []
    private let version: FeedFormat

    /// PHP: function __construct($version = RSS2)
    public init(_ version: FeedFormat = .rss2) {
        self.version = version
    }

    /// Set element (overwrites existing elements with elementName).
    /// PHP unset()s the key first, so a replaced element moves to the end —
    /// behaviour preserved.
    public func setElement(_ elementName: String, _ content: FeedContent?,
                           _ attributes: [(name: String, value: String)]? = nil) {
        elements.removeAll { $0.name == elementName }
        addElement(elementName, content, attributes)
    }

    public func setElement(_ elementName: String, _ content: String,
                           _ attributes: [(name: String, value: String)]? = nil) {
        setElement(elementName, FeedContent.text(content), attributes)
    }

    /// Add an element to the elements array.
    public func addElement(_ elementName: String, _ content: FeedContent?,
                           _ attributes: [(name: String, value: String)]? = nil) {
        let instance = FeedElementInstance(name: elementName, content: content, attributes: attributes)
        if let idx = elements.firstIndex(where: { $0.name == elementName }) {
            elements[idx].instances.append(instance)
        } else {
            elements.append((name: elementName, instances: [instance]))
        }
    }

    public func addElement(_ elementName: String, _ content: String,
                           _ attributes: [(name: String, value: String)]? = nil) {
        addElement(elementName, FeedContent.text(content), attributes)
    }

    /// Set multiple feed elements from an array (elements with attributes
    /// cannot be added this way, as in PHP).
    public func addElementArray(_ elementArray: [(name: String, content: FeedContent)]) {
        for (name, content) in elementArray {
            addElement(name, content)
        }
    }

    /// Return the collection of elements in this feed item.
    public func getElements() -> [(name: String, instances: [FeedElementInstance])] {
        elements
    }

    // MARK: Wrapper functions

    /// PHP: setDescription — 'summary' for ATOM, 'description' otherwise.
    public func setDescription(_ description: String) {
        let tag = (version == .atom) ? "summary" : "description"
        setElement(tag, .text(description))
    }

    public func setTitle(_ title: String) {
        setElement("title", .text(title))
    }

    /// Set the 'date' element of the feed item.
    public func setDate(_ date: Date) {
        let tag: String
        let value: String
        switch version {
        case .atom:
            tag = "updated"
            value = FeedItem.atomDateFormatter.string(from: date)
        case .rss2:
            tag = "pubDate"
            value = FeedItem.rssDateFormatter.string(from: date)
        default:
            tag = "dc:date"
            value = FeedItem.shortDateFormatter.string(from: date)
        }
        setElement(tag, .text(value))
    }

    /// PHP accepted a numeric Unix timestamp.
    public func setDate(_ timestamp: Int) {
        setDate(Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    /// PHP accepted a date string and ran it through strtotime().
    /// PORT NOTE: unparseable strings are ignored here; PHP would have
    /// produced the Unix epoch (strtotime() === false coerced to 0).
    public func setDate(_ dateString: String) {
        if let d = FeedDates.parse(dateString) {
            setDate(d)
        }
    }

    /// Set the 'link' element of the feed item.
    public func setLink(_ link: String) {
        if version == .rss2 || version == .rss1 {
            setElement("link", .text(link))
        } else {
            // PORT NOTE: dead code upstream — ATOM output was stripped and
            // FeedWriter::uuid() no longer exists in the PHP (calling this
            // there would be a fatal error). Kept working here using the
            // original ajaxray uuid() implementation (md5-derived).
            setElement("link", .text(""), [("href", link)])
            setElement("id", .text(FeedWriter.uuid(link, "urn:uuid:")))
        }
    }

    /// Set the 'enclosure' element (RSS 2.0 only). PHP spelling: setEncloser.
    public func setEncloser(_ url: String, _ length: String, _ type: String) {
        setElement("enclosure", .text(""), [("url", url), ("length", length), ("type", type)])
    }

    // MARK: Date formatters (UTC; PORT NOTE: PHP date() used server-local time)

    static let atomDateFormatter: DateFormatter = makeFormatter("yyyy-MM-dd'T'HH:mm:ssxxx") // DATE_ATOM
    static let rssDateFormatter: DateFormatter = makeFormatter("EEE, dd MMM yyyy HH:mm:ss xx") // DATE_RSS
    static let shortDateFormatter: DateFormatter = makeFormatter("yyyy-MM-dd")

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = format
        return f
    }
}

// MARK: - FeedWriter

public final class FeedWriter {
    private var selfURL: String?                                   // PHP $self
    private var alternate: (url: String, title: String)?
    private var related: (url: String, title: String)?
    private var hubs: [String] = []
    private var channels: [(name: String, content: FeedContent)] = [] // ordered, update-in-place
    private var items: [FeedItem] = []
    /// Tag names which would be CDATA-encoded — unused, the CDATA branch is
    /// commented out in the PHP as well.
    private let cdataEncoding = ["description", "content:encoded", "content", "subtitle", "summary"]
    private var xsl: String?
    private var simplejson = false
    private var version: FeedFormat

    public init(_ version: FeedFormat = .rss2) {
        self.version = version
        // Default values for essential channel elements, exactly as in PHP
        // (yes, "1 Feed" — the PHP concatenates the constant's int value).
        channels = [
            ("title", .text("\(version.rawValue) Feed")),
            ("link", .text("http://www.ajaxray.com/blog")),
        ]
    }

    public func setFormat(_ format: FeedFormat) {
        version = format
    }

    public func enableSimpleJson(_ enable: Bool = true) {
        simplejson = enable
    }

    /// The Content-Type header value the PHP emitted from generateFeed().
    /// PORT NOTE: header emission is the caller's job in Swift.
    public var contentTypeHeader: String? {
        switch version {
        case .rss2: return "text/xml; charset=UTF-8"
        case .json: return "application/json; charset=UTF-8"
        case .jsonp: return "application/javascript; charset=UTF-8"
        default: return nil
        }
    }

    /// Set a channel element. PHP array assignment keeps the original
    /// position when the key already exists — behaviour preserved.
    public func setChannelElement(_ elementName: String, _ content: FeedContent) {
        if let idx = channels.firstIndex(where: { $0.name == elementName }) {
            channels[idx].content = content
        } else {
            channels.append((name: elementName, content: content))
        }
    }

    public func setChannelElement(_ elementName: String, _ content: String) {
        setChannelElement(elementName, FeedContent.text(content))
    }

    public func setChannelElementsFromArray(_ elementArray: [(name: String, content: FeedContent)]) {
        for (name, content) in elementArray {
            setChannelElement(name, content)
        }
    }

    /// Generate the actual RSS/JSON output.
    /// PHP genarateFeed()/generateFeed() echoed; this returns the String.
    public func generateFeed() -> String {
        switch version {
        case .rss2:
            var out = printHead()
            out += printChannels()
            out += printItems()
            out += printTale()
            return out
        case .json, .jsonp:
            let root = buildJSON()
            if simplejson {
                return buildSimpleJSON(root).encoded()
            }
            return root.encoded()
        default:
            // ATOM/RSS1 generation was stripped upstream: every print helper
            // is a no-op for these versions, producing an empty string.
            return ""
        }
    }

    public func getItems() -> [FeedItem] {
        items
    }

    /// Create a new FeedItem for this feed's format.
    public func createNewItem() -> FeedItem {
        FeedItem(version)
    }

    public func addItem(_ feedItem: FeedItem) {
        items.append(feedItem)
    }

    // MARK: Wrapper functions

    public func setTitle(_ title: String) {
        setChannelElement("title", .text(title))
    }

    /// Add a PubSubHubbub hub to the channel element.
    public func addHub(_ hub: String) {
        hubs.append(hub)
    }

    /// Set XSL stylesheet URL (used by Chrome).
    public func setXsl(_ xsl: String) {
        self.xsl = xsl
    }

    /// Set TTL (minutes).
    public func setTtl(_ ttl: Int) {
        setChannelElement("ttl", .number(ttl))
    }

    /// Set self URL (atom:link rel="self").
    public func setSelf(_ url: String) {
        selfURL = url
    }

    public func setAlternate(_ url: String, _ title: String) {
        alternate = (url: url, title: title)
    }

    public func setRelated(_ url: String, _ title: String) {
        related = (url: url, title: title)
    }

    public func setDescription(_ description: String) {
        setChannelElement("description", .text(description))
    }

    public func setLink(_ link: String) {
        setChannelElement("link", .text(link))
    }

    public func setImage(_ title: String, _ link: String, _ url: String) {
        setChannelElement("image", .nested([
            ("title", .text(title)),
            ("link", .text(link)),
            ("url", .text(url)),
        ]))
    }

    /// Original ajaxray FeedWriter::uuid (md5-derived, 8-4-4-4-12). Referenced
    /// by FeedItem::setLink in ATOM mode; absent from the stripped PHP.
    public static func uuid(_ key: String? = nil, _ prefix: String = "") -> String {
        // PHP: $key = ($key == null) ? uniqid(rand()) : $key;
        let k = key ?? UUID().uuidString
        let chars = MD5.hexString(Array(k.utf8))
        func sub(_ start: Int, _ len: Int) -> String {
            let s = chars.index(chars.startIndex, offsetBy: start)
            return String(chars[s..<chars.index(s, offsetBy: len)])
        }
        return prefix + [sub(0, 8), sub(8, 4), sub(12, 4), sub(16, 4), sub(20, 12)].joined(separator: "-")
    }

    // MARK: - RSS 2.0 generation (private, mirrors the PHP print* helpers)

    private func printHead() -> String {
        var out = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n"
        if let xsl {
            out += "<?xml-stylesheet type=\"text/xsl\" href=\"\(Self.htmlspecialchars(xsl))\"?>\n"
        }
        out += "<rss version=\"2.0\" xmlns:atom=\"http://www.w3.org/2005/Atom\" xmlns:content=\"http://purl.org/rss/1.0/modules/content/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:media=\"http://search.yahoo.com/mrss/\">\n"
        return out
    }

    private func printTale() -> String {
        "</channel>\n</rss>"
    }

    private func printChannels() -> String {
        var out = "<channel>\n"
        for hub in hubs {
            // (double space after rel="hub" reproduced from the PHP)
            out += "<atom:link rel=\"hub\"  href=\"\(Self.htmlspecialchars(hub))\" />\n"
        }
        if let selfURL {
            out += "<atom:link rel=\"self\" href=\"\(Self.htmlspecialchars(selfURL))\" />\n"
        }
        if let alternate {
            out += "<atom:link rel=\"alternate\" title=\"\(Self.htmlspecialchars(alternate.title))\" href=\"\(Self.htmlspecialchars(alternate.url))\" />\n"
        }
        if let related {
            out += "<atom:link rel=\"related\" title=\"\(Self.htmlspecialchars(related.title))\" href=\"\(Self.htmlspecialchars(related.url))\" />\n"
        }
        for (name, content) in channels {
            out += makeNode(name, content)
        }
        return out
    }

    private func printItems() -> String {
        var out = ""
        for item in items {
            out += "<item>\n"
            for (_, instances) in item.getElements() {
                for instance in instances {
                    // Twitter and Open Graph elements are excluded from RSS
                    // output (they only appear in JSON), as in the PHP.
                    let lower = instance.name.lowercased()
                    if lower.hasPrefix("twitter:") || lower.hasPrefix("og:") { continue }
                    out += makeNode(instance.name, instance.content, instance.attributes)
                }
            }
            out += "</item>\n"
        }
        return out
    }

    /// Creates a single node in XML format (RSS2 branch of PHP makeNode).
    private func makeNode(_ tagName: String, _ tagContent: FeedContent?,
                          _ attributes: [(name: String, value: String)]? = nil) -> String {
        var attrText = ""
        if let attributes {
            for (key, value) in attributes {
                // PHP: " $key=\"".htmlspecialchars($value)."\" " — note the
                // leading and trailing spaces, reproduced faithfully.
                attrText += " \(key)=\"\(Self.htmlspecialchars(value))\" "
            }
        }
        var nodeText = "<\(tagName)\(attrText)>"
        switch tagContent {
        case .nested(let children):
            for (key, value) in children {
                nodeText += makeNode(key, value)
            }
        case .text(let s):
            nodeText += Self.htmlspecialchars(s)
        case .number(let n):
            nodeText += String(n)
        case nil:
            break
        }
        nodeText += "</\(tagName)>"
        return nodeText + "\n"
    }

    /// PHP htmlspecialchars with ENT_COMPAT: escapes & < > " (not ').
    static func htmlspecialchars(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "&", with: "&amp;")
        out = out.replacingOccurrences(of: "<", with: "&lt;")
        out = out.replacingOccurrences(of: ">", with: "&gt;")
        out = out.replacingOccurrences(of: "\"", with: "&quot;")
        return out
    }

    // MARK: - JSON generation

    /// PHP strtr($tagName, ':', '_')
    private func jsonKey(_ name: String) -> String {
        name.replacingOccurrences(of: ":", with: "_")
    }

    /// JSON branch of PHP makeNode.
    private func makeJSONNode(_ tagContent: FeedContent?,
                              _ attributes: [(name: String, value: String)]?) -> JSONValue {
        if (tagContent == nil || tagContent!.isPHPFalsy), let attributes, !attributes.isEmpty {
            return .object([("@attributes", .object(attributes.map { (jsonKey($0.name), .string($0.value)) }))])
        }
        return jsonValue(tagContent)
    }

    private func jsonValue(_ content: FeedContent?) -> JSONValue {
        switch content {
        case .nested(let children):
            return .object(children.map { (jsonKey($0.name), jsonValue($0.content)) })
        case .text(let s):
            return .string(s)
        case .number(let n):
            return .int(n)
        case nil:
            return .null
        }
    }

    /// Builds {"rss": {"@attributes": {...}, "channel": {..., "item": ...}}}
    private func buildJSON() -> JSONValue {
        var channelPairs: [(String, JSONValue)] = channels.map { (jsonKey($0.name), jsonValue($0.content)) }

        var itemObjects: [JSONValue] = []
        for item in items {
            var jsonItem: [(String, JSONValue)] = []
            for (name, instances) in item.getElements() {
                let key = jsonKey(name)
                if instances.count > 1 {
                    jsonItem.append((key, .array(instances.map { makeJSONNode($0.content, $0.attributes) })))
                } else if let instance = instances.first {
                    jsonItem.append((key, makeJSONNode(instance.content, instance.attributes)))
                }
            }
            itemObjects.append(.object(jsonItem))
        }
        if !itemObjects.isEmpty {
            // PHP: single item => object, multiple => array.
            channelPairs.append(("item", items.count > 1 ? .array(itemObjects) : itemObjects[0]))
        }

        return .object([
            ("rss", .object([
                ("@attributes", .object([("version", .string("2.0"))])),
                ("channel", .object(channelPairs)),
            ])),
        ])
    }

    /// The "simple" flat JSON object emitted when enableSimpleJson() is on.
    private func buildSimpleJSON(_ root: JSONValue) -> JSONValue {
        // Get first item.
        var jsonItem: [(String, JSONValue)] = []
        if case .object(let rootPairs) = root,
           case .object(let rssPairs)? = rootPairs.first(where: { $0.0 == "rss" })?.1,
           case .object(let channelPairs)? = rssPairs.first(where: { $0.0 == "channel" })?.1,
           let itemValue = channelPairs.first(where: { $0.0 == "item" })?.1 {
            switch itemValue {
            case .array(let arr):
                if case .object(let pairs)? = arr.first { jsonItem = pairs }
            case .object(let pairs):
                jsonItem = pairs
            default:
                break
            }
        }

        func str(_ key: String) -> String? {
            if case .string(let s)? = jsonItem.first(where: { $0.0 == key })?.1 { return s }
            return nil
        }

        // Defaults, in the exact key order of the PHP stdClass.
        var simple: [(String, JSONValue)] = [
            ("title", .null), ("excerpt", .null), ("date", .null), ("author", .null),
            ("language", .null), ("url", .null), ("effective_url", .null), ("domain", .null),
            ("word_count", .null), ("og_url", .null), ("og_title", .null),
            ("og_description", .null), ("og_image", .null), ("og_type", .null),
            ("twitter_card", .null), ("twitter_site", .null), ("twitter_creator", .null),
            ("twitter_image", .null), ("twitter_title", .null), ("twitter_description", .null),
            ("content", .null),
        ]
        func set(_ key: String, _ value: JSONValue) {
            if let idx = simple.firstIndex(where: { $0.0 == key }) {
                simple[idx].1 = value
            }
        }

        if let link = str("link") { set("url", .string(link)) }
        let effectiveURL = str("dc_identifier")
        if let effectiveURL { set("effective_url", .string(effectiveURL)) }
        // Domain: lowercased host, "www." stripped ('' when unparseable, as
        // PHP's strtolower(@parse_url(...)) would produce).
        var domain = ""
        if let effectiveURL, let host = URLComponents(string: effectiveURL)?.host {
            domain = host.lowercased()
            if domain.hasPrefix("www.") { domain.removeFirst(4) }
        }
        set("domain", .string(domain))

        if let title = str("title") { set("title", .string(title)) }
        if let lang = str("dc_language") { set("language", .string(lang)) }
        if let content = str("content_encoded") {
            set("content", .string(content))
            set("word_count", .int(Self.wordCount(content)))
            if let excerpt = str("description") { set("excerpt", .string(excerpt)) }
        } else if let description = str("description") {
            set("content", .string(description))
        }
        if let creator = str("dc_creator") { set("author", .string(creator)) }
        if let pubDate = str("pubDate"), let date = FeedDates.parse(pubDate) {
            // PHP: gmdate(DATE_ATOM, strtotime($pubDate))
            set("date", .string(Self.simpleJSONDateFormatter.string(from: date)))
        }
        for key in ["og_url", "og_title", "og_description", "og_image", "og_type",
                    "twitter_card", "twitter_site", "twitter_creator", "twitter_image",
                    "twitter_title", "twitter_description"] {
            if let value = str(key) { set(key, .string(value)) }
        }
        return .object(simple)
    }

    private static let simpleJSONDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxx" // DATE_ATOM, gmdate => +00:00
        return f
    }()

    /// PHP: count(preg_split('!\s+!', strip_tags($str), -1, PREG_SPLIT_NO_EMPTY))
    static func wordCount(_ html: String) -> Int {
        var text = ""
        var inTag = false
        for ch in html {
            if ch == "<" { inTag = true } else if ch == ">" { inTag = false } else if !inTag { text.append(ch) }
        }
        return text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{0B}" || $0 == "\u{0C}" }).count
    }
}

// MARK: - Ordered JSON with PHP json_encode-compatible escaping

/// Minimal JSON value preserving key insertion order (PHP objects/assoc
/// arrays keep insertion order; Foundation's JSONSerialization does not).
indirect enum JSONValue {
    case object([(String, JSONValue)])
    case array([JSONValue])
    case string(String)
    case int(Int)
    case null

    /// Serialize matching PHP json_encode defaults: '/' escaped as '\/',
    /// non-ASCII escaped as \uXXXX (UTF-16 code units).
    func encoded() -> String {
        switch self {
        case .null:
            return "null"
        case .int(let n):
            return String(n)
        case .string(let s):
            return JSONValue.encodeString(s)
        case .array(let values):
            return "[" + values.map { $0.encoded() }.joined(separator: ",") + "]"
        case .object(let pairs):
            let body = pairs.map { JSONValue.encodeString($0.0) + ":" + $0.1.encoded() }
            return "{" + body.joined(separator: ",") + "}"
        }
    }

    private static func encodeString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "/": out += "\\/"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value > 0x7E {
                    for unit in String(String.UnicodeScalarView([scalar])).utf16 {
                        out += String(format: "\\u%04x", unit)
                    }
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

// MARK: - MD5 (for FeedWriter.uuid; avoids any non-Foundation dependency)

enum MD5 {
    private static let s: [UInt32] = [
        7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
        5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
        4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
        6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
    ]

    private static let K: [UInt32] = (0..<64).map {
        UInt32(truncatingIfNeeded: Int64(abs(sin(Double($0 + 1))) * 4294967296.0))
    }

    static func hexString(_ message: [UInt8]) -> String {
        var msg = message
        let bitLength = UInt64(message.count) * 8
        msg.append(0x80)
        while msg.count % 64 != 56 { msg.append(0) }
        for i in 0..<8 {
            msg.append(UInt8(truncatingIfNeeded: bitLength >> (8 * UInt64(i))))
        }

        var a0: UInt32 = 0x67452301, b0: UInt32 = 0xefcdab89
        var c0: UInt32 = 0x98badcfe, d0: UInt32 = 0x10325476

        for chunkStart in stride(from: 0, to: msg.count, by: 64) {
            var M = [UInt32](repeating: 0, count: 16)
            for j in 0..<16 {
                let base = chunkStart + j * 4
                M[j] = UInt32(msg[base]) | (UInt32(msg[base + 1]) << 8)
                    | (UInt32(msg[base + 2]) << 16) | (UInt32(msg[base + 3]) << 24)
            }
            var A = a0, B = b0, C = c0, D = d0
            for i in 0..<64 {
                var F: UInt32
                var g: Int
                switch i {
                case 0..<16: F = (B & C) | (~B & D); g = i
                case 16..<32: F = (D & B) | (~D & C); g = (5 * i + 1) % 16
                case 32..<48: F = B ^ C ^ D; g = (3 * i + 5) % 16
                default: F = C ^ (B | ~D); g = (7 * i) % 16
                }
                F = F &+ A &+ K[i] &+ M[g]
                A = D
                D = C
                C = B
                B = B &+ (F << s[i] | F >> (32 - s[i]))
            }
            a0 = a0 &+ A; b0 = b0 &+ B; c0 = c0 &+ C; d0 = d0 &+ D
        }

        var out = ""
        for v in [a0, b0, c0, d0] {
            for i in 0..<4 {
                out += String(format: "%02x", UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))))
            }
        }
        return out
    }
}

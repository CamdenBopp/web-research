// SPDX-License-Identifier: AGPL-3.0-only
import Foundation

/// Port of Full-Text RSS config.php — the subset that makes sense outside a
/// PHP web host (web-server, API-key, APC/Zend-cache and proxy plumbing
/// dropped; caching is left to callers).
public struct FTROptions {
    public enum LinkHandling: String {
        case preserve, footnotes, remove
    }

    public enum TriState {
        case on, off, user
    }

    /// Maximum feed items to process without/with an explicit request.
    public var defaultEntries = 5
    public var maxEntries = 10

    /// Include full extracted content in output.
    public var content = true
    /// Include excerpt/summary in output.
    public var summary = false
    /// Rewrite relative URLs in extracted content to absolute ones.
    public var rewriteRelativeURLs = true
    /// Follow site-config single_page_link to a single-page view.
    public var singlePage = true
    /// Follow site-config next_page_link and stitch multi-page articles.
    public var multiPage = true
    /// Cap on multi-page fetches. PORT NOTE: PHP had no explicit cap (it only
    /// guarded against revisiting URLs); a bound is safer for a CLI.
    public var multiPageLimit = 20

    /// Prepended/appended to each item's content. Supports {url} and
    /// {effective-url} substitutions, like the PHP.
    public var messageToPrepend = ""
    public var messageToAppend = ""
    /// Shown in place of content when extraction fails.
    public var errorMessage = "[unable to retrieve full-text content]"

    public var keepEnclosures = true

    /// 0 = no language elements, 1 = use feed/page metadata (2 and 3 —
    /// n-gram text detection — are treated as 1; Text_LanguageDetect was not
    /// ported).
    public var detectLanguage = 1

    /// Skip items marked up as native ads.
    public var removeNativeAds = false

    /// If non-empty, only URLs containing one of these substrings are allowed.
    public var allowedURLs: [String] = []
    /// Otherwise, URLs containing any of these substrings are blocked.
    public var blockedURLs: [String] = []

    /// Prefer feed-provided item titles over extracted titles.
    public var favourFeedTitles = true
    /// Use post-redirect URL as the item link.
    public var favourEffectiveURL = false
    /// Drop items whose extraction failed instead of using errorMessage.
    public var excludeItemsOnFail = false
    /// links handling: preserve | footnotes | remove.
    public var links: LinkHandling = .preserve
    /// Remove images from extracted content.
    public var stripImages = false

    /// Site config directories, searched in order (custom first, standard last).
    public var siteConfigDirs: [String] = []

    /// Fingerprints: HTML fragment → pseudo-hostname for site config lookup.
    public var fingerprints: [String: String] = [
        "<meta name=\"generator\" content=\"Posterous\"": "fingerprint.posterous.com",
        "<meta content='blogger' name='generator'": "fingerprint.blogspot.com",
        "<meta name=\"generator\" content=\"Blogger\"": "fingerprint.blogspot.com",
        "<meta name=\"generator\" content=\"WordPress": "fingerprint.wordpress.com",
    ]

    /// URL rewriting: host substring → (search → replace) applied to the URL.
    public var rewriteURLs: [String: [String: String]] = [
        "docs.google.com": ["/Doc?": "/View?"],
        "tnr.com": ["tnr.com/article/": "tnr.com/print/article/"],
        ".m.wikipedia.org": [".m.wikipedia.org": ".wikipedia.org"],
        "m.vanityfair.com": ["m.vanityfair.com": "www.vanityfair.com"],
    ]

    /// Content-Type exceptions: mime (or bare type) → action.
    /// Actions: "exclude" drops the item, "link" replaces content with a link.
    public var contentTypeExc: [String: (action: String, name: String)] = [
        "application/pdf": ("link", "PDF"),
        "image": ("link", "Image"),
        "audio": ("link", "Audio"),
        "video": ("link", "Video"),
    ]

    public var debug = false

    public init() {}

    /// PHP url_allowed().
    public func urlAllowed(_ url: String) -> Bool {
        let lower = url.lowercased()
        if !allowedURLs.isEmpty {
            return allowedURLs.contains { lower.contains($0.lowercased()) }
        }
        return !blockedURLs.contains { lower.contains($0.lowercased()) }
    }
}

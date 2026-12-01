// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HTMLDOM
import Readability

/// Port of makefulltextfeed.php / extract.php — the orchestrator that turns a
/// partial feed (or a bare article URL) into a full-text feed.
///
/// PORT NOTES vs the PHP original:
/// - Zend/APC caching, API keys, JSONP, proxies and the web front-end are
///   dropped (host-environment concerns, not extraction logic).
/// - html5php serialization is replaced by libxml's HTML serializer.
/// - htmLawed XSS filtering is not ported (output is re-serialized from the
///   parsed DOM, which already normalizes markup).
/// - Text_LanguageDetect/CLD are not ported: detect_language 2/3 behave as 1.
public final class FullTextFeedGenerator {
    public enum AcceptMode: String {
        case auto, feed, html
    }

    public var options: FTROptions
    public let http: HttpClient
    let extractor: ContentExtractor

    public init(options: FTROptions = FTROptions()) {
        self.options = options
        self.http = HttpClient()
        self.extractor = ContentExtractor(store: SiteConfigStore(directories: options.siteConfigDirs))
        extractor.debug = options.debug
        // config.php fingerprints all search only the <head> region.
        extractor.fingerprints = options.fingerprints.mapValues { Fingerprint(hostname: $0, head: true) }
        extractor.stripImages = options.stripImages
    }

    func debug(_ msg: @autoclosure () -> String) {
        if options.debug {
            FileHandle.standardError.write(Data(("* " + msg() + "\n").utf8))
        }
    }

    // MARK: - URL preparation (scheme fixups + validate_url + rewrite_url)

    /// Port of the URL munging at the top of makefulltextfeed.php.
    public static func normalizeInputURL(_ raw: String) -> URL? {
        var url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = url.lowercased()
        if lower.hasPrefix("sec://") {
            url = "https://" + url.dropFirst(6)
        } else if lower.hasPrefix("feed://") {
            url = "http://" + url.dropFirst(7)
        }
        if !Preg.match("^https?://.+", url, [.caseInsensitive]) {
            url = "http://" + url
        }
        guard let parsed = URL(string: url), let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https", parsed.host != nil else { return nil }
        return parsed
    }

    /// Port of HumbleHttpAgent's rewriteUrls (config: $options->rewrite_url).
    func applyURLRewrites(_ url: String) -> String {
        var result = url
        for (hostFragment, replacements) in options.rewriteURLs where url.contains(hostFragment) {
            for (search, replace) in replacements {
                result = result.replacingOccurrences(of: search, with: replace)
            }
        }
        return result
    }

    // MARK: - Feed generation (the main loop of makefulltextfeed.php)

    public func makeFullTextFeed(url rawURL: String, accept: AcceptMode = .auto,
                                 maxItems: Int? = nil) async throws -> String {
        guard let url = FullTextFeedGenerator.normalizeInputURL(rawURL) else {
            throw FTRError.invalidURL(rawURL)
        }
        guard options.urlAllowed(url.absoluteString) else {
            throw FTRError.urlBlocked(url.absoluteString)
        }
        let max = min(maxItems ?? options.defaultEntries, options.maxEntries)

        // Try to process the URL as a feed (unless told it's HTML).
        var feed: ParsedFeed?
        var isDummyFeed = false
        if accept != .html {
            debug("Attempting to process URL as feed")
            // PHP identifies as PHP (not a browser) when fetching feeds.
            let response = try await http.get(url, headers: ["User-Agent": HttpClient.uaPHP])
            if response.status < 300 {
                feed = try? FeedParser.parse(data: response.data)
            }
            if feed == nil && accept == .feed {
                throw FTRError.feedParseFailed(url.absoluteString)
            }
            if let f = feed, f.items.isEmpty {
                throw FTRError.noFeedItems
            }
        }

        // Not a feed: treat the URL as a single-item feed (DummySingleItemFeed).
        if feed == nil {
            debug("Constructing a single-item feed from URL")
            isDummyFeed = true
            var item = ParsedFeedItem()
            item.permalink = url.absoluteString
            var dummy = ParsedFeed()
            dummy.title = ""
            dummy.descriptionText = "Content extracted from \(url.absoluteString)"
            dummy.link = url.absoluteString
            dummy.items = [item]
            feed = dummy
        }
        var parsedFeed = feed!

        // Set up output feed.
        let output = FeedWriter()
        output.setTitle(stripTags(parsedFeed.title ?? ""))
        output.setDescription(stripTags(parsedFeed.descriptionText ?? ""))
        output.setSelf(url.absoluteString)
        output.setLink(parsedFeed.link ?? url.absoluteString)

        // Gather item URLs (with blocklist + rewrite handling).
        let items = Array(parsedFeed.items.prefix(max))
        var permalinks: [Int: String] = [:]
        for (i, item) in items.enumerated() {
            guard var permalink = item.permalink?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !permalink.isEmpty else { continue }
            permalink = permalink.decodingHTMLEntities()
            // Colons in URL path segments sometimes arrive encoded.
            permalink = permalink.replacingOccurrences(of: "%3A", with: ":")
            guard options.urlAllowed(permalink) else {
                debug("URL blocked, skipping...")
                continue
            }
            permalinks[i] = applyURLRewrites(permalink)
        }

        // Fetch all item pages concurrently (port of $http->fetchAll()).
        var responses: [Int: HttpResponse] = [:]
        await withTaskGroup(of: (Int, HttpResponse?).self) { group in
            for (i, link) in permalinks {
                guard let linkURL = URL(string: link) else { continue }
                let client = http
                group.addTask {
                    (i, try? await client.get(linkURL))
                }
            }
            for await (i, response) in group {
                if let response { responses[i] = response }
            }
        }

        var itemCount = 0
        for (i, item) in items.enumerated() {
            debug("Processing feed item \(itemCount + 1)")
            var doContentExtraction = true
            var extractResult = false
            var extractedTitle = ""
            var html = ""
            var effectiveURL: String? = nil
            var contentBlock: XMLElement? = nil
            var mimeInfo: MimeActionInfo? = nil
            var readability: Readability? = nil

            var feedItemTitle = item.title.map { stripTags($0.decodingHTMLEntities()) }

            let newItem = output.createNewItem()
            newItem.setTitle(feedItemTitle ?? "")
            if let permalink = permalinks[i] {
                newItem.setLink(permalink)
            } else if let permalink = item.permalink {
                newItem.setLink(permalink)
            }

            if let permalink = permalinks[i], let response = responses[i], response.status < 300 {
                effectiveURL = response.effectiveURL.absoluteString
                if !options.urlAllowed(effectiveURL!) {
                    debug("URL blocked, skipping...")
                    continue
                }
                // Check if an action is defined for this Content-Type.
                mimeInfo = mimeActionInfo(contentType: response.contentType)
                if let info = mimeInfo, let action = info.action {
                    if action == "exclude" {
                        continue // skip this feed item entry
                    } else if action == "link" {
                        html = linkHTML(for: info, url: effectiveURL!)
                        extractedTitle = info.name
                        doContentExtraction = false
                    }
                }
                if doContentExtraction {
                    html = cleanBody(response.body)

                    // Check site config for a single-page URL; fetch it if found.
                    var isSinglePage = false
                    if options.singlePage,
                       let single = await getSinglePage(itemDescription: item.descriptionHTML,
                                                        html: html, url: effectiveURL!) {
                        isSinglePage = true
                        effectiveURL = single.effectiveURL.absoluteString
                        mimeInfo = mimeActionInfo(contentType: single.contentType)
                        if let info = mimeInfo, let action = info.action {
                            if action == "exclude" {
                                continue
                            } else if action == "link" {
                                html = linkHTML(for: info, url: effectiveURL!)
                                extractedTitle = info.name
                                doContentExtraction = false
                            }
                        }
                        if doContentExtraction {
                            html = cleanBody(single.body)
                            debug("Retrieved single-page view from \(effectiveURL!)")
                        }
                    }

                    if doContentExtraction {
                        debug("Attempting to extract content")
                        extractResult = extractor.process(html: html, url: effectiveURL!)
                        readability = extractor.readability

                        // Native ad?
                        if extractResult && extractor.isNativeAd() {
                            debug("This article appears to be a native ad")
                            if !isDummyFeed && options.removeNativeAds {
                                continue
                            }
                        }

                        var baseURL = getBaseURL(dom: readability?.dom, url: effectiveURL!)
                            ?? effectiveURL!
                        contentBlock = extractResult ? extractor.getContent() : nil
                        extractedTitle = extractResult ? (extractor.getTitle() ?? "") : ""

                        // Multi-page articles.
                        let isMultiPage = !isSinglePage && extractResult && extractor.getNextPageUrl() != nil
                        if options.multiPage, isMultiPage, options.content, let block = contentBlock {
                            debug("Attempting to process multi-page article")
                            var multiPageURLs: [String] = []
                            var multiPageContent: [XMLNode] = []
                            while let nextRelative = extractor.getNextPageUrl() {
                                debug("Processing next page: \(nextRelative)")
                                guard let nextPageURL = makeAbsolute(base: baseURL, url: nextRelative),
                                      !multiPageURLs.contains(nextPageURL),
                                      multiPageURLs.count < options.multiPageLimit
                                else {
                                    multiPageContent = []
                                    break
                                }
                                multiPageURLs.append(nextPageURL)
                                guard let pageURL = URL(string: nextPageURL),
                                      let response = try? await http.get(pageURL),
                                      response.status < 300,
                                      mimeActionInfo(contentType: response.contentType)?.action == nil,
                                      extractor.process(html: cleanBody(response.body), url: nextPageURL),
                                      let pageContent = extractor.getContent()
                                else {
                                    debug("Failed to process next page")
                                    multiPageContent = []
                                    break
                                }
                                multiPageContent.append(pageContent)
                            }
                            if multiPageContent.isEmpty, let dom = readability?.dom {
                                debug("Failed to extract all parts of multi-page article, so not going to include them")
                                let page = dom.createElement("p")
                                page.innerHTML = "<em>This article appears to continue on subsequent pages which we could not extract</em>"
                                multiPageContent = [page]
                            }
                            for page in multiPageContent {
                                if let imported = block.document.importNode(page, deep: true) {
                                    block.appendChild(imported)
                                }
                            }
                            _ = baseURL // silence unused when multipage disabled
                        }
                    }
                }
                // Use extracted title for both feed and item title on dummy feeds.
                if isDummyFeed {
                    output.setTitle(extractedTitle)
                    newItem.setTitle(extractedTitle)
                    feedItemTitle = extractedTitle
                } else if !options.favourFeedTitles && !extractedTitle.isEmpty {
                    debug("Using extracted title in generated feed")
                    newItem.setTitle(extractedTitle)
                }
            }

            var textSample: String? = nil
            if doContentExtraction {
                if !extractResult {
                    if options.excludeItemsOnFail {
                        debug("Failed to extract, so skipping (due to exclude on fail parameter)")
                        continue
                    }
                    html = options.errorMessage
                    // keep the original item description
                    html += item.descriptionHTML ?? item.contentHTML ?? ""
                } else if let block = contentBlock, let readability {
                    readability.clean(block, "select")
                    let baseURL = getBaseURL(dom: readability.dom, url: effectiveURL!) ?? effectiveURL!
                    if options.rewriteRelativeURLs {
                        makeAbsolute(base: baseURL, element: block)
                    }
                    if options.links == .footnotes, effectiveURL?.contains("wikipedia.org") != true {
                        readability.addFootnotes(block)
                    }
                    block.normalize()
                    for child in block.childNodes {
                        if child.nodeType == .text,
                           child.textContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            block.removeChild(child)
                        }
                    }
                    // remove nesting: <div><div><p>test</p></div></div> = <p>test</p>
                    var finalBlock = block
                    while finalBlock.childNodes.count == 1,
                          let onlyChild = finalBlock.firstChild as? XMLElement,
                          ["div", "article", "section", "header", "footer"].contains(finalBlock.tagName.lowercased()) {
                        finalBlock = onlyChild
                    }
                    // convert content block to HTML string
                    if ["div", "article", "section", "header", "footer", "li", "td"]
                        .contains(finalBlock.tagName.lowercased()) {
                        html = finalBlock.innerHTML
                    } else {
                        html = finalBlock.outerHTML
                    }
                    // post-processing cleanup
                    html = Preg.replace("<p>[\\s]*</p>", "", html)
                    html = html.replacingOccurrences(of: "<p>&nbsp;</p>", with: "")
                    if options.links == .remove {
                        html = Preg.replace("<a\\s+[^>]*>", "", html)
                        html = Preg.replace("</a>", "", html)
                    }
                    // text sample for language detection
                    let og = extractor.getOpenGraph()
                    var sample = (og["og:title"] ?? "")
                    if let d = og["og:description"] { sample += " " + d }
                    sample += String(finalBlock.textContent.prefix(3000))
                    textSample = sample
                    let permalinkForSub = item.permalink ?? ""
                    html = makeSubstitutions(options.messageToPrepend, url: permalinkForSub, effectiveURL: effectiveURL) + html
                    html += makeSubstitutions(options.messageToAppend, url: permalinkForSub, effectiveURL: effectiveURL)
                    contentBlock = finalBlock
                }
            }

            // guid
            if let guid = item.guid {
                let isPermalink = (guid == item.permalink) ? "true" : "false"
                newItem.addElement("guid", guid, [(name: "isPermaLink", value: isPermalink)])
            } else if let permalink = item.permalink {
                newItem.addElement("guid", permalink, [(name: "isPermaLink", value: "true")])
            }

            // add content
            if options.summary {
                var summary = ""
                if !doContentExtraction {
                    summary = html
                } else if let block = contentBlock {
                    // Try to get first few paragraphs
                    for para in block.getElementsByTagName("p") {
                        summary += Preg.replace("[\\n\\r\\t ]+", " ", para.textContent) + " "
                        if summary.count > 200 { break }
                    }
                    if summary.isEmpty { summary = html }
                } else {
                    summary = html
                }
                summary = excerpt(summary)
                newItem.setDescription(summary)
                if options.content {
                    newItem.setElement("content:encoded", html)
                }
            } else if options.content {
                newItem.setDescription(html)
            }

            // set date
            if let date = item.date {
                newItem.setDate(date)
            } else if let date = extractor.getDate() {
                newItem.setDate(date)
            }

            // add authors
            if let author = item.author, !author.isEmpty {
                newItem.addElement("dc:creator", author)
            } else if let author = extractor.getAuthors().first {
                // XPath often selects authors from other linked articles; PHP
                // takes only the first.
                newItem.addElement("dc:creator", author)
            }

            // add open graph + twitter card
            for (prop, val) in extractor.getOpenGraph().sorted(by: { $0.key < $1.key }) {
                newItem.addElement(prop, val)
            }
            for (prop, val) in extractor.getTwitterCard().sorted(by: { $0.key < $1.key }) {
                newItem.addElement(prop, val)
            }

            // add language
            if options.detectLanguage > 0 {
                var language = extractor.getLanguage()
                if language == nil || language!.isEmpty {
                    language = parsedFeed.language
                }
                _ = textSample // n-gram detection not ported (see PORT NOTES)
                if let language, !language.isEmpty, language.count < 7 {
                    newItem.addElement("dc:language", language)
                }
            }

            // add MIME type (if it appeared in our exclusion list)
            if let mime = mimeInfo?.mime {
                newItem.addElement("dc:format", mime)
            }
            // add effective URL (URL after redirects)
            if let effectiveURL {
                newItem.addElement("dc:identifier", removeURLCruft(effectiveURL))
                if options.favourEffectiveURL {
                    newItem.setLink(removeURLCruft(effectiveURL))
                }
            } else if let permalink = item.permalink {
                newItem.addElement("dc:identifier", removeURLCruft(permalink))
            }
            // native ad marker
            if extractor.isNativeAd() {
                newItem.addElement("dc:type", "Native Ad")
            }

            // enclosures
            if options.keepEnclosures {
                for enclosure in item.enclosures {
                    var attrs = [(name: "url", value: enclosure.url)]
                    if let type = enclosure.type { attrs.append((name: "type", value: type)) }
                    newItem.addElement("media:content", "", attrs)
                }
            }

            output.addItem(newItem)
            itemCount += 1
        }

        return output.generateFeed()
    }

    // MARK: - Simple extraction (port of extract.php)

    public struct ArticleExtract {
        public var title: String
        public var content: String
        public var excerpt: String
        public var author: String?
        public var date: String?
        public var language: String?
        public var url: String
        public var effectiveURL: String
        public var opengraph: [String: String]
        public var twitterCard: [String: String]
        public var nativeAd: Bool
    }

    public func extract(url rawURL: String) async throws -> ArticleExtract {
        guard let url = FullTextFeedGenerator.normalizeInputURL(rawURL) else {
            throw FTRError.invalidURL(rawURL)
        }
        guard options.urlAllowed(url.absoluteString) else {
            throw FTRError.urlBlocked(url.absoluteString)
        }
        let response = try await http.get(URL(string: applyURLRewrites(url.absoluteString)) ?? url)
        guard response.status < 300 else {
            throw FTRError.httpError(response.status)
        }
        var html = cleanBody(response.body)
        var effectiveURL = response.effectiveURL.absoluteString

        if options.singlePage,
           let single = await getSinglePage(itemDescription: nil, html: html, url: effectiveURL) {
            effectiveURL = single.effectiveURL.absoluteString
            html = cleanBody(single.body)
        }

        let extractResult = extractor.process(html: html, url: effectiveURL)
        let readability = extractor.readability
        var contentHTML = options.errorMessage
        var excerptText = ""
        if extractResult, let block = extractor.getContent(), let readability {
            readability.clean(block, "select")
            let baseURL = getBaseURL(dom: readability.dom, url: effectiveURL) ?? effectiveURL
            if options.rewriteRelativeURLs {
                makeAbsolute(base: baseURL, element: block)
            }
            block.normalize()
            contentHTML = block.innerHTML
            var summary = ""
            for para in block.getElementsByTagName("p") {
                summary += Preg.replace("[\\n\\r\\t ]+", " ", para.textContent) + " "
                if summary.count > 200 { break }
            }
            excerptText = excerpt(summary.isEmpty ? block.textContent : summary)
        }
        return ArticleExtract(
            title: extractResult ? (extractor.getTitle() ?? "") : "",
            content: contentHTML,
            excerpt: excerptText,
            author: extractor.getAuthors().first,
            date: extractor.getDate().map { ISO8601DateFormatter().string(from: $0) },
            language: extractor.getLanguage(),
            url: url.absoluteString,
            effectiveURL: effectiveURL,
            opengraph: extractor.getOpenGraph(),
            twitterCard: extractor.getTwitterCard(),
            nativeAd: extractor.isNativeAd()
        )
    }

    // MARK: - Helpers (ports of the free functions in makefulltextfeed.php)

    struct MimeActionInfo {
        var mime: String
        var type: String
        var subtype: String
        var action: String?
        var name: String
    }

    /// Port of get_mime_action_info() (works on the parsed Content-Type
    /// rather than raw header text).
    func mimeActionInfo(contentType: String?) -> MimeActionInfo? {
        guard let contentType,
              let m = Preg.firstMatch("^([-\\w]+)/([-\\w\\+]+)", contentType) else { return nil }
        var info = MimeActionInfo(mime: m[0].lowercased(), type: m[1].lowercased(),
                                  subtype: m[2].lowercased(), action: nil, name: "")
        for key in [info.mime, info.type] {
            if let exc = options.contentTypeExc[key] {
                info.action = exc.action
                info.name = exc.name
                break
            }
        }
        return info
    }

    func linkHTML(for info: MimeActionInfo, url: String) -> String {
        if info.type == "image" {
            return "<a href=\"\(url)\"><img src=\"\(url)\" alt=\"\(info.name)\" /></a>"
        }
        return "<a href=\"\(url)\">Download \(info.name)</a>"
    }

    /// Remove strange things, as the PHP puts it.
    func cleanBody(_ body: String) -> String {
        body.replacingOccurrences(of: "</[>", with: "")
    }

    /// Port of get_base_url(): string(//head/base/@href), resolved if relative.
    func getBaseURL(dom: HTMLDocument?, url: String) -> String? {
        guard let dom else { return nil }
        let xpath = XPath(document: dom)
        guard case .string(let base) = xpath.evaluate("string(//head/base/@href)"),
              !base.isEmpty else { return nil }
        if !Preg.match("^https?://", base, [.caseInsensitive]) {
            return makeAbsolute(base: url, url: base)
        }
        return base
    }

    /// Port of get_single_page(): follow site-config single_page_link.
    func getSinglePage(itemDescription: String?, html: String, url: String) async -> HttpResponse? {
        debug("Looking for site config files to see if single page link exists")
        let siteConfig = extractor.buildSiteConfig(url: url, html: html)
        var patterns: [String] = []
        var sourceHTML = html
        if !siteConfig.singlePageLink.isEmpty {
            patterns = siteConfig.singlePageLink
        } else if !siteConfig.singlePageLinkInFeed.isEmpty, let itemDescription {
            // single page link xpath is targeted at the feed item description
            patterns = siteConfig.singlePageLinkInFeed
            sourceHTML = itemDescription
        }
        guard !patterns.isEmpty else { return nil }

        let readability = Readability(html: sourceHTML, url: url)
        let xpath = XPath(document: readability.dom)
        var singlePageURL: String? = nil
        outer: for pattern in patterns {
            // Do we have conditions?
            if let condition = siteConfig.getIfPageContainsCondition("single_page_link", pattern) {
                guard case .nodeSet(let nodes) = xpath.evaluate(condition), !nodes.isEmpty else {
                    continue
                }
            }
            switch xpath.evaluate(pattern) {
            case .string(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    singlePageURL = trimmed
                    break outer
                }
            case .nodeSet(let nodes):
                for node in nodes {
                    if let el = node as? XMLElement, el.hasAttribute("href") {
                        singlePageURL = el.getAttribute("href")
                        break outer
                    } else if node.nodeType == .attribute {
                        let value = node.nodeValue ?? node.textContent
                        if !value.isEmpty {
                            singlePageURL = value
                            break outer
                        }
                    }
                }
            default:
                continue
            }
        }
        let baseURL = getBaseURL(dom: readability.dom, url: url) ?? url
        guard let found = singlePageURL,
              let absolute = makeAbsolute(base: baseURL, url: found),
              absolute != url,
              let fetchURL = URL(string: absolute),
              let response = try? await http.get(fetchURL, headers: ["Referer": absolute]),
              response.status < 300 else { return nil }
        return response
    }

    /// Port of make_absolute_str() using Foundation URL resolution.
    func makeAbsolute(base: String, url: String) -> String? {
        if Preg.match("^https?://", url, [.caseInsensitive]) {
            return url
        }
        // remove '//' in URL path (prevents URLs from resolving properly)
        var baseString = base
        if var components = URLComponents(string: base) {
            components.path = Preg.replace("//+", "/", components.path)
            baseString = components.string ?? base
        }
        guard let baseURL = URL(string: baseString),
              let resolved = URL(string: url.trimmingCharacters(in: .whitespaces), relativeTo: baseURL)
        else { return nil }
        return resolved.absoluteURL.absoluteString
    }

    /// Port of make_absolute()/make_absolute_attr(): rewrite a/href and
    /// img/src attributes to absolute URLs.
    func makeAbsolute(base: String, element: XMLElement) {
        for (tag, attr) in [("a", "href"), ("img", "src")] {
            for e in element.getElementsByTagName(tag) {
                makeAbsoluteAttr(base: base, element: e, attr: attr)
            }
            if element.tagName.lowercased() == tag {
                makeAbsoluteAttr(base: base, element: element, attr: attr)
            }
        }
    }

    private func makeAbsoluteAttr(base: String, element: XMLElement, attr: String) {
        guard element.hasAttribute(attr) else { return }
        var url = element.getAttribute(attr)
            .replacingOccurrences(of: "%20", with: " ")
            .trimmingCharacters(in: .whitespaces)
        url = url.replacingOccurrences(of: " ", with: "%20")
        if !Preg.match("https?://", url, [.caseInsensitive]) {
            if let absolute = makeAbsolute(base: base, url: url) {
                element.setAttribute(attr, absolute)
            }
        }
    }

    /// Port of get_excerpt() (WordPress-derived, 55 words + ellipsis).
    func excerpt(_ text: String, numWords: Int = 55, more: String = "…") -> String {
        var t = stripTags(text)
        var words = Preg.split("[\\n\\r\\t ]+", t).filter { !$0.isEmpty }
        if words.count > numWords {
            words = Array(words.prefix(numWords))
            t = words.joined(separator: " ") + more
        } else {
            t = words.joined(separator: " ")
        }
        return Preg.replace("^[\\p{Z}\\p{C}]+|[\\p{Z}\\p{C}]+$", "", t)
    }

    /// Port of remove_url_cruft(): strip utm_* query parameters.
    func removeURLCruft(_ url: String) -> String {
        Preg.replace("(\\?|&)utm_[a-z]+=[^&]+", "", url)
    }

    func makeSubstitutions(_ string: String, url: String, effectiveURL: String?) -> String {
        guard !string.isEmpty else { return string }
        return string
            .replacingOccurrences(of: "{url}", with: url.escapingHTMLSpecialChars())
            .replacingOccurrences(of: "{effective-url}",
                                  with: (effectiveURL ?? "").escapingHTMLSpecialChars())
    }

    func stripTags(_ html: String) -> String {
        Preg.replace("<[^>]*>", "", html)
    }
}

public enum FTRError: Error, CustomStringConvertible {
    case invalidURL(String)
    case urlBlocked(String)
    case feedParseFailed(String)
    case noFeedItems
    case httpError(Int)

    public var description: String {
        switch self {
        case .invalidURL(let u): return "Invalid URL supplied: \(u)"
        case .urlBlocked: return "URL blocked"
        case .feedParseFailed(let u): return "Sorry, couldn't parse as feed: \(u)"
        case .noFeedItems: return "Sorry, no feed items found"
        case .httpError(let s): return "HTTP error \(s)"
        }
    }
}

/// Date string parsing for extractor-provided dates (ISO 8601 and common
/// RFC 822 forms — SimplePie handled this in PHP).
public enum DateParsing {
    private static let iso = ISO8601DateFormatter()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let formats = [
        "EEE, dd MMM yyyy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm Z",
        "dd MMM yyyy HH:mm:ss Z",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
        "yyyy-MM-dd",
        "MMMM d, yyyy",
        "d MMMM yyyy",
    ]

    public static func parse(_ string: String) -> Date? {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if let d = iso.date(from: s) ?? isoFractional.date(from: s) { return d }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        for format in formats {
            formatter.dateFormat = format
            if let d = formatter.date(from: s) { return d }
        }
        return nil
    }
}

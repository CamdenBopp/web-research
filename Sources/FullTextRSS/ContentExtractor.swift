// SPDX-License-Identifier: AGPL-3.0-only
/**
 * Content Extractor
 *
 * Uses patterns specified in site config files and auto detection (hNews/PHP Readability)
 * to extract content from HTML files.
 *
 * Swift port of FiveFilters Full-Text RSS ContentExtractor.php
 * @version 1.4
 * @date 2017-09-25
 * @author Keyvan Minoukadeh
 * @copyright 2017 Keyvan Minoukadeh
 * @license http://www.gnu.org/licenses/agpl-3.0.html AGPL v3
 */

import Foundation
import HTMLDOM
import Readability

// PORT NOTE: Foundation also exports XMLNode/XMLElement (the NSXML* classes)
// on macOS; these aliases pin the names to the HTMLDOM wrappers we build on.
public typealias XMLNode = HTMLDOM.XMLNode
public typealias XMLElement = HTMLDOM.XMLElement

/// Fingerprint target. PHP allowed the fingerprints map values to be either a
/// plain hostname string or an array('hostname' => ..., 'head' => bool); this
/// struct covers both shapes.
public struct Fingerprint {
    public var hostname: String
    /// When true, only the first 8000 characters of the HTML are searched.
    public var head: Bool

    public init(hostname: String, head: Bool = false) {
        self.hostname = hostname
        self.head = head
    }
}

public final class ContentExtractor {
    // PORT NOTE: PHP's static $tidy_config is omitted — the tidy extension has
    // no Swift equivalent here. libxml2's HTML_PARSE_RECOVER (used by
    // HTMLDocument.parse) already repairs broken markup.

    var html: String?
    var config: SiteConfig?
    var userSubmittedConfig: SiteConfig?
    var title: String?
    var nativeAd = false
    var author: [String] = []
    var language: String?
    // PORT NOTE: PHP stores a unix timestamp (strtotime result); this port uses
    // Foundation's Date.
    var date: Date?
    var body: XMLElement?
    var success = false
    var nextPageUrl: String?
    var opengraph: [String: String] = [:]
    var twitterCard: [String: String] = [:]
    // PORT NOTE: only 'libxml' is actually available in this port; the parser
    // selection logic is kept for config compatibility but HTMLDocument always
    // parses with libxml (which is also what PHP's DOMDocument used).
    public var allowedParsers = ["libxml", "html5php"]
    public var defaultParser = "libxml"
    public var parserOverride: String?
    // PORT NOTE: dictionary iteration order is unspecified in Swift, unlike
    // PHP's insertion-ordered arrays. Fingerprint checks are order-independent
    // in practice (first substring hit wins).
    public var fingerprints: [String: Fingerprint] = [:]
    public var stripImages = false
    public var readability: Readability?
    public var debug = false
    // PORT NOTE: kept for API fidelity; memory usage reporting from PHP's
    // debug() is not available, so this flag currently has no effect.
    public var debugVerbose = false

    /// The site-config loader (PHP kept this state in SiteConfig statics; see
    /// SiteConfigStore).
    public let siteConfigStore: SiteConfigStore

    // PHP: __construct($path, $fallback=null) { SiteConfig::set_config_path($path, $fallback); }
    public init(path: String, fallback: String? = nil) {
        siteConfigStore = SiteConfigStore(path: path, fallback: fallback)
    }

    public init(store: SiteConfigStore) {
        siteConfigStore = store
    }

    // PORT NOTE: renamed from PHP's debug() to avoid clashing with the public
    // `debug` flag property; memory usage output (debugVerbose) is omitted.
    private func debugLog(_ msg: @autoclosure () -> String) {
        if debug {
            print("* \(msg())")
        }
    }

    public func reset() {
        // we do not reset userSubmittedConfig (it gets reused)
        html = nil
        readability = nil
        config = nil
        title = nil
        nativeAd = false
        body = nil
        author = []
        language = nil
        date = nil
        nextPageUrl = nil
        success = false
        opengraph = [:]
        twitterCard = [:]
    }

    public func findHostUsingFingerprints(_ html: String) -> String? {
        debugLog("Checking fingerprints...")
        let head = String(html.prefix(8000))
        for (fp, fphost) in fingerprints {
            let lookin = fphost.head ? head : html
            if lookin.contains(fp) {
                debugLog("Found match: \(fphost.hostname)")
                return fphost.hostname
            }
        }
        debugLog("No fingerprint matches")
        return nil
    }

    // returns SiteConfig instance (joined in order: exact match, wildcard, fingerprint, global, default)
    public func buildSiteConfig(url: String, html: String = "") -> SiteConfig {
        // extract host name
        // PORT NOTE: PHP used parse_url(); URL(string:) is stricter, so odd URLs
        // may yield no host (PHP's @parse_url could also return null there).
        var host = URL(string: url)?.host ?? ""
        host = host.lowercased()
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        // let's build from site_config/custom/ and standard/
        // if no match, use defaults
        let config = siteConfigStore.build(host) ?? SiteConfig()
        // load fingerprint config?
        if config.autodetectOnFailure(useDefault: true) == true {
            // check HTML for fingerprints
            if !fingerprints.isEmpty, let fphost = findHostUsingFingerprints(html) {
                if let configFingerprint = siteConfigStore.build(fphost) {
                    debugLog("Appending site config settings from \(fphost) (fingerprint match)")
                    config.append(configFingerprint)
                }
            }
        }
        // load global config?
        if config.autodetectOnFailure(useDefault: true) == true {
            if let configGlobal = siteConfigStore.build("global", exactHostMatch: true) {
                debugLog("Appending site config settings from global.txt")
                config.append(configGlobal)
            }
        }
        return config
    }

    // returns true on success, false on failure
    // smartTidy indicates that if tidy is used and no results are produced, we will
    // try again without it. Tidy helps us deal with PHP's patchy HTML parsing most of the time
    // but it has problems of its own which we try to avoid with this option.
    // PORT NOTE: tidy is unavailable in Swift, so `tidied` below can never
    // become true and the retry never fires; the parameter and control flow are
    // kept for fidelity with the PHP original.
    @discardableResult
    public func process(html: String, url: String, smartTidy: Bool = true) -> Bool {
        var html = html
        reset()
        // use user submitted config and merge it with regular one
        let config: SiteConfig
        if let userConfig = userSubmittedConfig {
            debugLog("Using user-submitted site config")
            config = userConfig
            if config.autodetectOnFailure(useDefault: true) == true {
                debugLog("Merging user-submitted site config with site config files associated with this URL and/or content")
                config.append(buildSiteConfig(url: url, html: html))
            }
        } else {
            config = buildSiteConfig(url: url, html: html)
        }
        self.config = config

        // do string replacements
        if !config.findString.isEmpty {
            if config.findString.count == config.replaceString.count {
                var count = 0
                for (find, replace) in zip(config.findString, config.replaceString) {
                    let (replaced, occurrences) = PHPString.strReplace(find, replace, html)
                    if occurrences > 0 {
                        count += occurrences
                        html = replaced
                    }
                }
                debugLog("Strings replaced: \(count) (find_string and/or replace_string)")
            } else {
                debugLog("Skipped string replacement - incorrect number of find-replace strings in site config")
            }
        }

        // load and parse html
        var parser: String
        if let override = parserOverride {
            // from querystring: &parser=xxx
            parser = override
        } else {
            // from site config file: parser: xxx
            parser = config.parser(useDefault: true) ?? defaultParser
        }
        // for backword compatibility...
        if parser == "html5lib" { parser = "html5php" }
        if !allowedParsers.contains(parser) {
            debugLog("HTML parser \(parser) not listed, using \(defaultParser) instead")
            parser = defaultParser
        }
        // PORT NOTE: PHP switched to the Gumbo extension when available; not
        // applicable here — HTMLDocument always parses with libxml.

        // use tidy (if it exists)?
        // This fixes problems with some sites which would otherwise
        // trouble DOMDocument's HTML parsing. (Although sometimes it
        // makes matters worse, which is why you can override it in site config files.)
        // PORT NOTE: no tidy in this port. libxml's RECOVER mode already cleans
        // the markup. PHP would run tidy here when config.tidy() && smartTidy
        // (and the parser isn't an HTML5 one with tidy undeclared), setting
        // `tidied = true` and keeping the pre-tidy HTML in originalHTML.
        let tidied = false
        let originalHTML = html

        debugLog("Attempting to parse HTML with \(parser)")
        // PORT NOTE: the Swift Readability initializer takes no parser argument
        // (PHP passed $_parser through).
        let readability = Readability(html: html, url: url)
        self.readability = readability

        // we use xpath to find elements in the given HTML document
        // see http://en.wikipedia.org/wiki/XPath_1.0
        let xpath = XPath(document: readability.dom)

        // try to get next page link
        nextPageLoop: for pattern in config.nextPageLink {
            let elems = xpath.evaluate(pattern)
            if case .string(let s) = elems {
                nextPageUrl = phpTrim(s)
                break nextPageLoop
            } else if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                for item in nodes {
                    if let el = item as? XMLElement, el.hasAttribute("href") {
                        nextPageUrl = el.getAttribute("href")
                        break nextPageLoop
                    } else if item.nodeType == .attribute, !item.textContent.isEmpty {
                        // DOMAttr with a value
                        nextPageUrl = item.textContent
                        break nextPageLoop
                    }
                }
            }
        }

        // check if this is a native ad
        for pattern in config.nativeAdClue {
            let elems = xpath.evaluate(pattern)
            if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                nativeAd = true
                break
            }
        }

        // try to get title
        for pattern in config.title {
            // debugLog("Trying \(pattern)")
            let elems = xpath.evaluate(pattern)
            if case .string(let s) = elems {
                title = phpTrim(s)
                debugLog("Title expression evaluated as string: \(title ?? "")")
                debugLog("...XPath match: \(pattern)")
                break
            } else if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                title = nodes[0].textContent
                debugLog("Title matched: \(title ?? "")")
                debugLog("...XPath match: \(pattern)")
                // remove title from document
                // PORT NOTE: PHP's parentNode->removeChild() throws (and is
                // silently caught) when the matched node is an attribute,
                // leaving it in place — mirrored here.
                if nodes[0].nodeType != .attribute {
                    nodes[0].remove()
                }
                break
            }
        }

        // try to get author (if it hasn't already been set)
        if author.isEmpty {
            for pattern in config.author {
                let elems = xpath.evaluate(pattern)
                if case .string(let s) = elems {
                    if phpTrim(s) != "" {
                        author.append(phpTrim(s))
                        debugLog("Author expression evaluated as string: \(phpTrim(s))")
                        debugLog("...XPath match: \(pattern)")
                        break
                    }
                } else if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                    for elem in nodes {
                        guard elem.parentNode != nil else { continue }
                        author.append(phpTrim(elem.textContent))
                        debugLog("Author matched: \(phpTrim(elem.textContent))")
                    }
                    if !author.isEmpty {
                        debugLog("...XPath match: \(pattern)")
                        break
                    }
                }
            }
        }

        // try to get language
        let langXpath = ["//html[@lang]/@lang", "//meta[@name=\"DC.language\"]/@content"]
        for pattern in langXpath {
            let elems = xpath.evaluate(pattern)
            if case .string(let s) = elems {
                if phpTrim(s) != "" {
                    language = phpTrim(s)
                    debugLog("Language matched: \(language ?? "")")
                    break
                }
            } else if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                for elem in nodes {
                    guard elem.parentNode != nil else { continue }
                    language = phpTrim(elem.textContent)
                    debugLog("Language matched: \(language ?? "")")
                }
                if let l = language, !l.isEmpty { break }
            }
        }

        // try to get open graph elements
        let ogElems = xpath.query("//head//meta[@property='og:title' or @property='og:type' or @property='og:url' or @property='og:image' or @property='og:description']")
        // check for matches
        if !ogElems.isEmpty {
            debugLog("Extracting Open Graph elements")
            for elem in ogElems {
                guard let el = elem as? XMLElement else { continue }
                if el.hasAttribute("content") {
                    let prop = el.getAttribute("property").lowercased()
                    let val = el.getAttribute("content")
                    // currently one of each is returned, so we keep the first one
                    if opengraph[prop] == nil {
                        opengraph[prop] = val
                    }
                }
            }
        }

        // try to get Twitter Card elements
        // TODO (from PHP): add more, but multiple colons, e.g. twitter:site:id cause problems
        // for RSS validation (namespace). For the others, maybe only return in JSON output
        let twitterElems = xpath.query("//head//meta[@name='twitter:card' or @name='twitter:site' or @name='twitter:creator' or @name='twitter:description' or @name='twitter:title' or @name='twitter:image']")
        // check for matches
        if !twitterElems.isEmpty {
            debugLog("Extracting Twiter Card elements")
            for elem in twitterElems {
                guard let el = elem as? XMLElement else { continue }
                if el.hasAttribute("content") {
                    let prop = el.getAttribute("name").lowercased()
                    let val = el.getAttribute("content")
                    // currently one of each is returned, so we keep the first one
                    if twitterCard[prop] == nil {
                        twitterCard[prop] = val
                    }
                }
            }
        }

        // try to get date
        for pattern in config.date {
            let elems = xpath.evaluate(pattern)
            if case .string(let s) = elems {
                date = Self.strtotime(s.trimmingCharacters(in: Self.phpDateTrimSet))
            } else if case .nodeSet(let nodes) = elems, !nodes.isEmpty {
                let dateText = nodes[0].textContent
                date = Self.strtotime(dateText.trimmingCharacters(in: Self.phpDateTrimSet))
                // remove date from document
                // nodes[0].remove()
            }
            if date == nil {
                date = nil
            } else {
                debugLog("Date matched: \(Self.debugDateFormatter.string(from: date!))")
                debugLog("...XPath match: \(pattern)")
                break
            }
        }

        // strip elements (using xpath expressions)
        for pattern in config.strip {
            let elems = xpath.query(pattern)
            // check for matches
            if !elems.isEmpty {
                debugLog("Stripping \(elems.count) elements (strip: \(pattern))")
                for elem in elems.reversed() {
                    if elem.parentNode != nil || elem.parentIsDocument {
                        // PORT NOTE: covers both PHP branches — DOMAttr via
                        // removeAttributeNode and other nodes via removeChild;
                        // xmlUnlinkNode handles attributes too.
                        elem.remove()
                    }
                }
            }
        }

        // strip elements (using id and class attribute values)
        for string in config.stripIdOrClass {
            let s = string.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\"", with: "")
            let elems = xpath.query("//*[contains(@class, '\(s)') or contains(@id, '\(s)')]")
            // check for matches
            if !elems.isEmpty {
                debugLog("Stripping \(elems.count) elements (strip_id_or_class: \(s))")
                for elem in elems.reversed() {
                    elem.remove()
                }
            }
        }

        // strip images (using src attribute values)
        for string in config.stripImageSrc {
            let s = string.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\"", with: "")
            let elems = xpath.query("//img[contains(@src, '\(s)')]")
            // check for matches
            if !elems.isEmpty {
                debugLog("Stripping \(elems.count) elements (strip_image_src: \(s))")
                for elem in elems.reversed() {
                    elem.remove()
                }
            }
        }

        // strip elements using Readability.com and Instapaper.com ignore class names
        // .entry-unrelated and .instapaper_ignore
        // See https://www.readability.com/publishers/guidelines/#view-plainGuidelines
        // and http://blog.instapaper.com/post/730281947
        let ignoreElems = xpath.query("//*[contains(concat(' ',normalize-space(@class),' '),' entry-unrelated ') or contains(concat(' ',normalize-space(@class),' '),' instapaper_ignore ')]")
        // check for matches
        if !ignoreElems.isEmpty {
            debugLog("Stripping \(ignoreElems.count) .entry-unrelated,.instapaper_ignore elements")
            for elem in ignoreElems.reversed() {
                elem.remove()
            }
        }

        // strip elements that contain style="display: none;"
        let displayNoneElems = xpath.query("//*[contains(@style,'display:none')]")
        // check for matches
        if !displayNoneElems.isEmpty {
            debugLog("Stripping \(displayNoneElems.count) elements with inline display:none style")
            for elem in displayNoneElems.reversed() {
                elem.remove()
            }
        }

        // strip empty a elements
        let emptyAnchorElems = xpath.query("//a[not(./*) and normalize-space(.)='']")
        // check for matches
        if !emptyAnchorElems.isEmpty {
            debugLog("Stripping \(emptyAnchorElems.count) empty a elements")
            for elem in emptyAnchorElems.reversed() {
                elem.remove()
            }
        }

        // strip img srcset/sizes attributes with relative URIs (src should be present and will be absolutised)
        // TODO (from PHP): absolutize srcset values rather than removing them
        // To remove srcset from all image elements, site config files can contain: strip: //img/@srcset
        let srcsetElems = xpath.query("//img[@srcset and not(contains(@srcset, '//'))]")
        // check for matches
        if !srcsetElems.isEmpty {
            debugLog("Stripping \(srcsetElems.count) srcset attributes")
            for elem in srcsetElems {
                guard let el = elem as? XMLElement else { continue }
                el.removeAttribute("srcset")
                if el.hasAttribute("sizes") {
                    el.removeAttribute("sizes")
                }
            }
        }

        // try to get body
        bodyLoop: for pattern in config.body {
            let elems = xpath.query(pattern)
            // check for matches
            if !elems.isEmpty {
                debugLog("Body matched")
                debugLog("...XPath match: \(pattern)")
                if elems.count == 1 {
                    // PORT NOTE: body is typed XMLElement; a non-element match
                    // (possible but unused in practice) is ignored here.
                    body = elems[0] as? XMLElement
                    // prune (clean up elements that may not be content)
                    if config.prune(useDefault: true) == true, let b = body {
                        debugLog("...pruning content")
                        readability.prepArticle(b)
                    }
                    break bodyLoop
                } else {
                    let bodyDiv = readability.dom.createElement("div")
                    body = bodyDiv
                    debugLog("\(elems.count) body elems found")
                    for elem in elems {
                        guard elem.parentNode != nil else { continue }
                        var elemIsDescendant = false
                        for parent in bodyDiv.childNodes {
                            if isDescendant(parent, elem) {
                                elemIsDescendant = true
                                break
                            }
                        }
                        if elemIsDescendant {
                            debugLog("...element is child of another body element, skipping.")
                        } else {
                            // prune (clean up elements that may not be content)
                            if config.prune(useDefault: true) == true {
                                debugLog("Pruning content")
                                if let prunable = elem as? XMLElement { readability.prepArticle(prunable) }
                            }
                            debugLog("...element added to body")
                            bodyDiv.appendChild(elem)
                        }
                    }
                    if bodyDiv.hasChildNodes { break bodyLoop }
                }
            }
        }

        // auto detect?
        var detectTitle = false, detectBody = false, detectAuthor = false, detectDate = false
        // detect title?
        if title == nil {
            if config.title.isEmpty || config.autodetectOnFailure(useDefault: true) == true {
                detectTitle = true
            }
        }
        // detect body?
        if body == nil {
            if config.body.isEmpty || config.autodetectOnFailure(useDefault: true) == true {
                detectBody = true
            }
        }
        // detect author?
        if author.isEmpty {
            if config.author.isEmpty || config.autodetectOnFailure(useDefault: true) == true {
                detectAuthor = true
            }
        }
        // detect date?
        if date == nil {
            if config.date.isEmpty || config.autodetectOnFailure(useDefault: true) == true {
                detectDate = true
            }
        }

        // check for hNews
        if detectTitle || detectBody {
            // check for hentry
            let hentryElems = xpath.query("//*[contains(concat(' ',normalize-space(@class),' '),' hentry ')]")
            if !hentryElems.isEmpty {
                debugLog("hNews: found hentry")
                let hentry = hentryElems[0]

                if detectTitle {
                    // check for entry-title
                    let elems = xpath.query(".//*[contains(concat(' ',normalize-space(@class),' '),' entry-title ')]", hentry)
                    if !elems.isEmpty {
                        title = elems[0].textContent
                        debugLog("hNews: found entry-title: \(title ?? "")")
                        // remove title from document
                        elems[0].remove()
                        detectTitle = false
                    }
                }

                if detectDate {
                    // check for time element with pubdate attribute
                    let elems = xpath.query(".//time[@pubdate or @pubDate] | .//abbr[contains(concat(' ',normalize-space(@class),' '),' published ')]", hentry)
                    if !elems.isEmpty {
                        date = Self.strtotime(phpTrim(elems[0].textContent))
                        // remove date from document
                        // elems[0].remove()
                        if let d = date {
                            debugLog("hNews: found publication date: \(Self.debugDateFormatter.string(from: d))")
                            detectDate = false
                        } else {
                            date = nil
                        }
                    }
                }

                if detectAuthor {
                    // check for time element with pubdate attribute
                    let elems = xpath.query(".//*[contains(concat(' ',normalize-space(@class),' '),' vcard ') and (contains(concat(' ',normalize-space(@class),' '),' author ') or contains(concat(' ',normalize-space(@class),' '),' byline '))]", hentry)
                    if !elems.isEmpty {
                        let authorElem = elems[0]
                        let fn = xpath.query(".//*[contains(concat(' ',normalize-space(@class),' '),' fn ')]", authorElem)
                        if !fn.isEmpty {
                            for fnElem in fn {
                                if phpTrim(fnElem.textContent) != "" {
                                    author.append(phpTrim(fnElem.textContent))
                                    debugLog("hNews: found author: \(phpTrim(fnElem.textContent))")
                                }
                            }
                        } else {
                            if phpTrim(authorElem.textContent) != "" {
                                author.append(phpTrim(authorElem.textContent))
                                debugLog("hNews: found author: \(phpTrim(authorElem.textContent))")
                            }
                        }
                        detectAuthor = author.isEmpty
                    }
                }

                // check for entry-content.
                // according to hAtom spec, if there are multiple elements marked entry-content,
                // we include all of these in the order they appear - see http://microformats.org/wiki/hatom#Entry_Content
                if detectBody {
                    let elems = xpath.query(".//*[contains(concat(' ',normalize-space(@class),' '),' entry-content ')]", hentry)
                    if !elems.isEmpty {
                        debugLog("hNews: found entry-content")
                        if elems.count == 1 {
                            // what if it's empty? (some sites misuse hNews - place their content outside an empty entry-content element)
                            let e = elems[0]
                            if (e as? XMLElement)?.tagName == "img" || phpTrim(e.textContent) != "" {
                                body = e as? XMLElement
                                // prune (clean up elements that may not be content)
                                if config.prune(useDefault: true) == true, let b = body {
                                    debugLog("Pruning content")
                                    readability.prepArticle(b)
                                }
                                detectBody = false
                            } else {
                                debugLog("hNews: skipping entry-content - appears not to contain content")
                            }
                        } else {
                            let bodyDiv = readability.dom.createElement("div")
                            body = bodyDiv
                            debugLog("\(elems.count) entry-content elems found")
                            for elem in elems {
                                guard elem.parentNode != nil else { continue }
                                var elemIsDescendant = false
                                for parent in bodyDiv.childNodes {
                                    if isDescendant(parent, elem) {
                                        elemIsDescendant = true
                                        break
                                    }
                                }
                                if elemIsDescendant {
                                    debugLog("Element is child of another body element, skipping.")
                                } else {
                                    // prune (clean up elements that may not be content)
                                    if config.prune(useDefault: true) == true {
                                        debugLog("Pruning content")
                                        if let prunable = elem as? XMLElement { readability.prepArticle(prunable) }
                                    }
                                    debugLog("Element added to body")
                                    bodyDiv.appendChild(elem)
                                }
                            }
                            detectBody = false
                        }
                    }
                }
            }
        }

        // check for elements marked with instapaper_title
        if detectTitle {
            // check for instapaper_title
            let elems = xpath.query("//*[contains(concat(' ',normalize-space(@class),' '),' instapaper_title ')]")
            if !elems.isEmpty {
                title = elems[0].textContent
                debugLog("Title found (.instapaper_title): \(title ?? "")")
                // remove title from document
                elems[0].remove()
                detectTitle = false
            }
        }
        // check for elements marked with instapaper_body
        if detectBody {
            let elems = xpath.query("//*[contains(concat(' ',normalize-space(@class),' '),' instapaper_body ')]")
            if !elems.isEmpty {
                debugLog("body found (.instapaper_body)")
                body = elems[0] as? XMLElement
                // prune (clean up elements that may not be content)
                if config.prune(useDefault: true) == true, let b = body {
                    debugLog("Pruning content")
                    readability.prepArticle(b)
                }
                detectBody = false
            }
        }

        // check for elements marked with itemprop="articleBody" (from Schema.org)
        if detectBody {
            let elems = xpath.query("//*[@itemprop='articleBody']")
            if !elems.isEmpty {
                debugLog("body found (Schema.org itemprop=\"articleBody\")")
                if elems.count == 1 {
                    // what if it's empty? (content placed outside an empty itemprop='articleBody' element)
                    let e = elems[0]
                    if (e as? XMLElement)?.tagName == "img" || phpTrim(e.textContent) != "" {
                        body = e as? XMLElement
                        // prune (clean up elements that may not be content)
                        if config.prune(useDefault: true) == true, let b = body {
                            debugLog("Pruning content")
                            readability.prepArticle(b)
                        }
                        detectBody = false
                    } else {
                        debugLog("Schema.org: skipping itemprop=\"articleBody\" - appears not to contain content")
                    }
                } else {
                    let bodyDiv = readability.dom.createElement("div")
                    body = bodyDiv
                    debugLog("\(elems.count) itemprop=\"articleBody\" elems found")
                    for elem in elems {
                        guard elem.parentNode != nil else { continue }
                        var elemIsDescendant = false
                        for parent in bodyDiv.childNodes {
                            if isDescendant(parent, elem) {
                                elemIsDescendant = true
                                break
                            }
                        }
                        if elemIsDescendant {
                            debugLog("Element is child of another body element, skipping.")
                        } else {
                            // prune (clean up elements that may not be content)
                            if config.prune(useDefault: true) == true {
                                debugLog("Pruning content")
                                if let prunable = elem as? XMLElement { readability.prepArticle(prunable) }
                            }
                            debugLog("Element added to body")
                            bodyDiv.appendChild(elem)
                        }
                    }
                    detectBody = false
                }
            }
        }

        // Find author in rel="author" marked element
        // We only use this if there's exactly one.
        // If there's more than one, it could indicate more than
        // one author, but it could also indicate that we're processing
        // a page listing different articles with different authors.
        if detectAuthor {
            let elems = xpath.query("//a[contains(concat(' ',normalize-space(@rel),' '),' author ')]")
            if elems.count == 1 {
                let authorText = phpTrim(elems[0].textContent)
                if authorText != "" {
                    debugLog("Author found (rel=\"author\"): \(authorText)")
                    author.append(authorText)
                    detectAuthor = false
                }
            }
        }
        // PORT NOTE: PHP never reads detectAuthor after this point; silence the
        // "written but never read" analysis by consuming it.
        _ = detectAuthor

        // Find date in Open Graph meta element
        // http://ogp.me/#no_vertical
        if detectDate {
            let elems = xpath.query("//meta[@property='article:published_time' and @content]")
            if elems.count == 1 {
                let content = (elems[0] as? XMLElement)?.getAttribute("content") ?? ""
                date = Self.strtotime(phpTrim(content))
                if let d = date {
                    debugLog("Date found (article:published_time): \(Self.debugDateFormatter.string(from: d))")
                    detectDate = false
                } else {
                    date = nil
                }
            }
        }

        // Find date in pubdate marked time element
        // For the same reason given above, we only use this
        // if there's exactly one element.
        if detectDate {
            let elems = xpath.query("//time[@pubdate or @pubDate]")
            if elems.count == 1 {
                date = Self.strtotime(phpTrim(elems[0].textContent))
                // remove date from document
                // elems[0].remove()
                if let d = date {
                    debugLog("Date found (pubdate marked time element): \(Self.debugDateFormatter.string(from: d))")
                    detectDate = false
                } else {
                    date = nil
                }
            }
        }
        _ = detectDate

        // still missing title or body, so we detect using Readability
        var readabilitySuccess = false // PHP local $success
        if detectTitle || detectBody {
            debugLog("Using Readability")
            // clone body if we're only using Readability for title (otherwise it may interfere with body element)
            if body != nil {
                body = body?.cloneNode(deep: true) as? XMLElement
            }
            readabilitySuccess = readability.initialize()
        }
        if detectTitle {
            debugLog("Detecting title")
            title = readability.getTitle()?.textContent
        }
        if detectBody && readabilitySuccess {
            debugLog("Detecting body")
            body = readability.getContent()
            if let b = body, b.childNodes.count == 1, let first = b.firstChild, first.nodeType == .element {
                body = first as? XMLElement
            }
            // prune (clean up elements that may not be content)
            if config.prune(useDefault: true) == true, let b = body {
                debugLog("Pruning content")
                readability.prepArticle(b)
            }
        }
        if let body = body {
            // remove scripts
            removeScripts(body)
            // remove any h1-h6 elements that appear as first thing in the body
            // and which match our title
            if let t = title, t != "" {
                var firstChild = body.firstChild
                while let fc = firstChild, fc.nodeType != .element {
                    firstChild = fc.nextSibling
                }
                if let fc = firstChild as? XMLElement,
                   ["h1", "h2", "h3", "h4", "h5", "h6"].contains(fc.tagName.lowercased()),
                   phpTrim(fc.textContent).lowercased() == phpTrim(t).lowercased() {
                    body.removeChild(fc)
                }
            }
            // prevent self-closing iframes
            // better to do this or to look for all elements not matching known void elements?
            // Will requesting HTML5 output using HTML5-PHP fix this issue?
            let dontSelfClose = ["iframe", "h1", "h2", "h3", "h4", "h5", "h6"]
            for tagname in dontSelfClose {
                if body.tagName == tagname {
                    if !body.hasChildNodes {
                        if tagname == "iframe" {
                            body.appendChild(body.ownerDocument.createTextNode("[embedded content]"))
                        } else {
                            body.appendChild(body.ownerDocument.createTextNode(""))
                        }
                    }
                } else {
                    let elems = body.getElementsByTagName(tagname)
                    for e in elems.reversed() {
                        if !e.hasChildNodes {
                            if tagname == "iframe" {
                                e.appendChild(body.ownerDocument.createTextNode("[embedded content]"))
                            } else {
                                e.appendChild(body.ownerDocument.createTextNode(""))
                            }
                        }
                    }
                }
            }
            // remove image lazy loading - WordPress plugin http://wordpress.org/extend/plugins/lazy-load/
            // the plugin replaces the src attribute to point to a 1x1 gif and puts the original src
            // inside the data-lazy-src attribute. It also places the original image inside a noscript element
            // next to the amended one.
            let lazyElems = xpath.query(".//img[@data-lazy-src]", body)
            for elem in lazyElems.reversed() {
                guard let e = elem as? XMLElement else { continue }
                // let's see if we can grab image from noscript
                if let next = e.nextSibling, next.nodeName == "noscript" {
                    // PORT NOTE: PHP used createDocumentFragment()+appendXML();
                    // HTMLDocument.createFragment is the equivalent here.
                    let inner = (next as? XMLElement)?.innerHTML ?? ""
                    let fragNodes = e.ownerDocument.createFragment(html: inner)
                    if let parent = next.parentNode {
                        for n in fragNodes {
                            parent.insertBefore(n, next)
                        }
                        parent.removeChild(next)
                    }
                    e.remove()
                } else {
                    // Use data-lazy-src as src value
                    e.setAttribute("src", e.getAttribute("data-lazy-src"))
                    e.removeAttribute("data-lazy-src")
                }
            }
            // now let's deal with another lazy load technique. Example:
            // <img src="data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==" class="lazyload"
            // data-src="http://i68.tinypic.com/2jabu8.jpg" alt="Image and video hosting by TinyPic" border="0" />
            let dataSrcElems = xpath.query(".//img[@data-src and (contains(@src, 'data:image') or contains(@src, '.gif'))]", body)
            for elem in dataSrcElems.reversed() {
                guard let e = elem as? XMLElement else { continue }
                e.setAttribute("src", e.getAttribute("data-src"))
                e.removeAttribute("data-src")
            }
            // Strip images?
            if stripImages && body.hasChildNodes {
                // (PHP passed $this->body as context, but the absolute // paths
                // evaluate from the document root — same libxml behaviour here.)
                let elems = xpath.query("//figure | //img | //figcaption", body)
                // check for matches
                if !elems.isEmpty {
                    debugLog("Stripping images: \(elems.count) img/figure/figcaption elements")
                    for elem in elems.reversed() {
                        if elem.parentNode != nil || elem.parentIsDocument {
                            elem.remove()
                        }
                    }
                }
            } else {
                // If there's an og:image, but we have no images in the article, let's place it at the beginning of the article.
                if config.insertDetectedImage(useDefault: true) == true && body.hasChildNodes,
                   let ogImage = opengraph["og:image"], ogImage.hasPrefix("http") {
                    let elems = xpath.query(".//img", body)
                    if elems.isEmpty {
                        let fragNodes = body.ownerDocument.createFragment(html: "<div><img src=\"\(ogImage.escapingHTMLSpecialChars())\" class=\"ff-og-image-inserted\" /></div>")
                        let first = body.firstChild
                        for n in fragNodes {
                            body.insertBefore(n, first)
                        }
                    }
                }
            }

            self.success = true
        }

        // if we've had no success and we've used tidy, there's a chance
        // that tidy has messed up. So let's try again without tidy...
        // PORT NOTE: unreachable in this port (tidied is always false) — kept
        // for control-flow fidelity with the PHP original.
        if !self.success && tidied && smartTidy {
            debugLog("Trying again without tidy")
            process(html: originalHTML, url: url, smartTidy: false)
        }

        return self.success
    }

    private func isDescendant(_ parent: XMLNode, _ child: XMLNode) -> Bool {
        var node = child.parentNode
        while let n = node {
            if n.isSameNode(parent) { return true }
            node = n.parentNode
        }
        return false
    }

    // PORT NOTE: PHP called $this->readability->removeScripts(), which is not
    // part of the Swift Readability contract; replicated here (it removes all
    // script elements under the given node).
    private func removeScripts(_ node: XMLElement) {
        for script in node.getElementsByTagName("script").reversed() {
            script.remove()
        }
    }

    public func setUserSubmittedConfig(_ configString: String) {
        userSubmittedConfig = SiteConfig.buildFromString(configString)
    }

    public func getContent() -> XMLElement? {
        return body
    }

    public func getOpenGraph() -> [String: String] {
        return opengraph
    }

    public func getTwitterCard() -> [String: String] {
        return twitterCard
    }

    public func isNativeAd() -> Bool {
        return nativeAd
    }

    public func getTitle() -> String? {
        return title
    }

    public func getAuthors() -> [String] {
        return author
    }

    public func getLanguage() -> String? {
        return language
    }

    public func getDate() -> Date? {
        return date
    }

    public func getSiteConfig() -> SiteConfig? {
        return config
    }

    public func getNextPageUrl() -> String? {
        return nextPageUrl
    }

    // MARK: - Date helpers

    /// PHP trim charlist used around date strings: "; \t\n\r\0\x0B".
    static let phpDateTrimSet = CharacterSet(charactersIn: "; \t\n\r\u{00}\u{0B}")

    /// Formatter matching PHP's date('Y-m-d H:i:s', ...) used in debug output.
    static let debugDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(identifier: "UTC")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    // PORT NOTE: approximation of PHP's strtotime() for the date formats that
    // actually appear in web articles (ISO 8601, RFC 2822 and a set of common
    // fallbacks). Returns nil where PHP returned false.
    static func strtotime(_ input: String) -> Date? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        for f in isoFormatters {
            if let d = f.date(from: s) { return d }
        }
        for f in fallbackDateFormatters {
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    private static let isoFormatters: [ISO8601DateFormatter] = {
        let optionSets: [ISO8601DateFormatter.Options] = [
            [.withInternetDateTime, .withFractionalSeconds],
            [.withInternetDateTime],
            [.withFullDate],
        ]
        return optionSets.map { opts in
            let f = ISO8601DateFormatter()
            f.formatOptions = opts
            return f
        }
    }()

    private static let fallbackDateFormatters: [DateFormatter] = {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, dd MMM yyyy HH:mm Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "dd MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZZZZZ",
            "yyyy-MM-dd'T'HH:mm:ssZ",
            "yyyy-MM-dd'T'HH:mm:ss",
            "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy-MM-dd HH:mm",
            "yyyy-MM-dd",
            "yyyy/MM/dd",
            "MM/dd/yyyy",
            "dd.MM.yyyy",
            "MMMM d, yyyy h:mm a",
            "MMMM d, yyyy",
            "d MMMM yyyy HH:mm",
            "d MMMM yyyy",
            "d MMM yyyy",
        ]
        return formats.map { fmt in
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.timeZone = TimeZone(identifier: "UTC")
            df.dateFormat = fmt
            return df
        }
    }()
}

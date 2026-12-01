// SPDX-License-Identifier: AGPL-3.0-only
/**
 * Site Config
 *
 * Each instance of this class should hold extraction patterns and other directives
 * for a website. See ContentExtractor class to see how it's used.
 *
 * Swift port of FiveFilters Full-Text RSS SiteConfig.php
 * @version 1.1
 * @date 2017-09-25
 * @author Keyvan Minoukadeh
 * @copyright 2017 Keyvan Minoukadeh
 * @license http://www.gnu.org/licenses/agpl-3.0.html AGPL v3
 */

import Foundation
import HTMLDOM

/// PHP trim() default character list: " \t\n\r\0\x0B".
let phpDefaultTrimSet = CharacterSet(charactersIn: " \t\n\r\u{00}\u{0B}")

func phpTrim(_ s: String) -> String {
    s.trimmingCharacters(in: phpDefaultTrimSet)
}

public final class SiteConfig {
    // Use first matching element as title (0 or more xpath expressions)
    public var title: [String] = []

    // Use first matching element as body (0 or more xpath expressions)
    public var body: [String] = []

    // Use first matching element as author (0 or more xpath expressions)
    public var author: [String] = []

    // Use first matching element as date (0 or more xpath expressions)
    public var date: [String] = []

    // Strip elements matching these xpath expressions (0 or more)
    public var strip: [String] = []

    // Strip elements which contain these strings (0 or more) in the id or class attribute
    public var stripIdOrClass: [String] = []

    // Strip images which contain these strings (0 or more) in the src attribute
    public var stripImageSrc: [String] = []

    // Mark article as a native ad if any of these expressions match (0 or more xpath expressions)
    public var nativeAdClue: [String] = []

    // Additional HTTP headers to send (associative array)
    public var httpHeader: [String: String] = [:]

    // Process HTML with tidy before creating DOM (bool or nil if undeclared)
    // PORT NOTE: tidy is a no-op in this port (no tidy extension); the flag is
    // still parsed and honoured for control flow in ContentExtractor.
    public var tidy: Bool? = nil
    let defaultTidy = true // used if undeclared

    // Autodetect title/body if xpath expressions fail to produce results.
    // Note that this applies to title and body separately, ie.
    //   * if we get a body match but no title match, this option will determine whether we autodetect title
    //   * if neither match, this determines whether we autodetect title and body.
    // Also note that this only applies when there is at least one xpath expression in title or body, ie.
    //   * if title and body are both empty (no xpath expressions), this option has no effect (both title and body will be auto-detected)
    //   * if there's an xpath expression for title and none for body, body will be auto-detected and this option will determine whether we auto-detect title if the xpath expression for it fails to produce results.
    // Usage scenario: you want to extract something specific from a set of URLs, e.g. a table, and if the table is not found, you want to ignore the entry completely. Auto-detection is unlikely to succeed here, so you construct your patterns and set this option to false. Another scenario may be a site where auto-detection has proven to fail (or worse, picked up the wrong content).
    // bool or nil if undeclared
    public var autodetectOnFailure: Bool? = nil
    let defaultAutodetectOnFailure = true // used if undeclared

    // Clean up content block - attempt to remove elements that appear to be superfluous
    // bool or nil if undeclared
    public var prune: Bool? = nil
    let defaultPrune = true // used if undeclared

    // Test URL - if present, can be used to test the config above
    public var testUrl: [String] = []

    // Test URL contains - one or more snippets of text from the article body.
    // Used to determine if the extraction rules for the site are still valid (ie. still extracting relevant content)
    // Keys should be one or more of the test URLs supplied, and value an array of strings to look for.
    public var testContains: [String: [String]] = [:]

    // If page contains - XPath expression. Used to determine if the preceding rule gets evaluated or not.
    // Currently only works with single_page_link.
    public var ifPageContains: [String: [String: String]] = [:]

    // Single-page link - should identify a link element or URL pointing to the page holding the entire article
    // This is useful for sites which split their articles across multiple pages. Links to such pages tend to
    // display the first page with links to the other pages at the bottom. Often there is also a link to a page
    // which displays the entire article on one page (e.g. 'print view').
    // This should be an XPath expression identifying the link to that page. If present and we find a match,
    // we will retrieve that page and the rest of the options in this config will be applied to the new page.
    public var singlePageLink: [String] = []

    public var nextPageLink: [String] = []

    // Single-page link in feed? - same as above, but patterns applied to item description HTML taken from feed
    public var singlePageLinkInFeed: [String] = []

    // Which parser to use for turning raw HTML into a DOMDocument (either 'libxml' or 'html5lib')
    // string or nil if undeclared
    // PORT NOTE: only libxml is available in this port; the value is parsed and
    // carried through for compatibility, but HTMLDocument always uses libxml.
    public var parser: String? = nil
    let defaultParser = "libxml" // used if undeclared

    // Insert detected image (currently only og:image) into beginning of extracted article
    // Only does this if extracted article contains no images
    // bool or nil if undeclared
    public var insertDetectedImage: Bool? = nil
    let defaultInsertDetectedImage = true // used if undeclared

    // Strings to search for in HTML before processing begins (used with replaceString)
    public var findString: [String] = []
    // Strings to replace those found in findString before HTML processing begins
    public var replaceString: [String] = []

    // the options below cannot be set in the config files which this class represents

    public static var debug = false
    // PORT NOTE: APC caching (SiteConfig::$apc, use_apc, apc_add/apc_fetch) has no
    // Swift equivalent and is dropped; the in-memory dictionary cache lives in
    // SiteConfigStore below.
    static let hostnameRegex = "^(([a-zA-Z0-9-]*[a-zA-Z0-9])\\.)*([A-Za-z0-9-]*[A-Za-z0-9])$"

    public init() {}

    // PORT NOTE: renamed from PHP's static debug() to avoid clashing with the
    // static `debug` flag property.
    static func debugLog(_ msg: @autoclosure () -> String) {
        if debug {
            print("* \(msg())")
        }
    }

    // MARK: - Accessors (PHP methods returning value-or-default)

    // return bool or nil
    public func insertDetectedImage(useDefault: Bool = true) -> Bool? {
        if useDefault { return insertDetectedImage ?? defaultInsertDetectedImage }
        return insertDetectedImage
    }

    // return bool or nil
    public func tidy(useDefault: Bool = true) -> Bool? {
        if useDefault { return tidy ?? defaultTidy }
        return tidy
    }

    // return bool or nil
    public func prune(useDefault: Bool = true) -> Bool? {
        if useDefault { return prune ?? defaultPrune }
        return prune
    }

    // return string or nil
    public func parser(useDefault: Bool = true) -> String? {
        if useDefault { return parser ?? defaultParser }
        return parser
    }

    // return bool or nil
    public func autodetectOnFailure(useDefault: Bool = true) -> Bool? {
        if useDefault { return autodetectOnFailure ?? defaultAutodetectOnFailure }
        return autodetectOnFailure
    }

    // MARK: - Merging

    /// PHP array_unique: dedupe while preserving the first occurrence.
    static func arrayUnique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for v in values where seen.insert(v).inserted {
            out.append(v)
        }
        return out
    }

    public func append(_ newconfig: SiteConfig) {
        // check for commands where we accept multiple statements (no test_url)
        // append array elements for this config variable from newconfig to this config
        title = Self.arrayUnique(title + newconfig.title)
        body = Self.arrayUnique(body + newconfig.body)
        author = Self.arrayUnique(author + newconfig.author)
        date = Self.arrayUnique(date + newconfig.date)
        strip = Self.arrayUnique(strip + newconfig.strip)
        stripIdOrClass = Self.arrayUnique(stripIdOrClass + newconfig.stripIdOrClass)
        stripImageSrc = Self.arrayUnique(stripImageSrc + newconfig.stripImageSrc)
        singlePageLink = Self.arrayUnique(singlePageLink + newconfig.singlePageLink)
        singlePageLinkInFeed = Self.arrayUnique(singlePageLinkInFeed + newconfig.singlePageLinkInFeed)
        nextPageLink = Self.arrayUnique(nextPageLink + newconfig.nextPageLink)
        nativeAdClue = Self.arrayUnique(nativeAdClue + newconfig.nativeAdClue)

        // special handling of commands where key is important and config values
        // being appended should not overwrite existing ones
        // (PHP: array_merge($newconfig->$var, $this->$var) — existing values win)
        httpHeader = newconfig.httpHeader.merging(httpHeader) { _, existing in existing }

        // special handling of if_page_contains directive
        for varName in ["single_page_link"] {
            if let mine = ifPageContains[varName], let theirs = newconfig.ifPageContains[varName] {
                ifPageContains[varName] = theirs.merging(mine) { _, existing in existing }
            } else if let theirs = newconfig.ifPageContains[varName] {
                ifPageContains[varName] = theirs
            }
        }

        // check for single statement commands
        // we do not overwrite existing non null values
        if tidy == nil { tidy = newconfig.tidy }
        if prune == nil { prune = newconfig.prune }
        if parser == nil { parser = newconfig.parser }
        if autodetectOnFailure == nil { autodetectOnFailure = newconfig.autodetectOnFailure }
        if insertDetectedImage == nil { insertDetectedImage = newconfig.insertDetectedImage }

        // treat find_string and replace_string separately (don't apply array_unique) (thanks fabrizio!)
        // append array elements for this config variable from newconfig to this config
        findString = findString + newconfig.findString
        replaceString = replaceString + newconfig.replaceString
    }

    // Add test_contains to last test_url
    public func addTestContains(_ testContains: String) {
        if let key = testUrl.last {
            self.testContains[key, default: []].append(testContains)
        }
    }

    // Add if_page_contains
    // TODO (from PHP): Expand so it can be used with other rules too
    public func addIfPageContainsCondition(_ ifPageContains: String) {
        if let key = singlePageLink.last {
            self.ifPageContains["single_page_link", default: [:]][key] = ifPageContains
        }
    }

    public func getIfPageContainsCondition(_ directiveName: String, _ directiveValue: String) -> String? {
        return ifPageContains[directiveName]?[directiveValue]
    }

    // MARK: - Parsing config file format

    public static func buildFromString(_ string: String) -> SiteConfig {
        let configLines = string.components(separatedBy: "\n")
        return buildFromArray(configLines)
    }

    public static func buildFromArray(_ lines: [String]) -> SiteConfig {
        let config = SiteConfig()
        for rawLine in lines {
            let line = phpTrim(rawLine)

            // skip comments, empty lines
            if line.isEmpty || line.hasPrefix("#") { continue }

            // get command
            // (PHP: explode(':', $line, 2) — if there's no colon ':', skip this line)
            guard let colon = line.firstIndex(of: ":") else { continue }
            var command = phpTrim(String(line[..<colon]))
            let val = phpTrim(String(line[line.index(after: colon)...]))
            // $val can be empty, e.g. replace_string:
            if command.isEmpty { continue }

            // strip_attr is now an alias for strip.
            // In FTR 3.8 we can strip attributes from elements, not only the elements themselves
            // e.g. strip: //img/@srcset (removes srcset attribute from all img elements)
            // but for backward compatibility (to avoid errors with new config files + old version of FTR)
            // we've introduced strip_attr and we'll recommend using that in our public site config rep.
            // strip_attr: //img/@srcset
            if command == "strip_attr" { command = "strip" }

            switch command {
            // check for commands where we accept multiple statements
            case "title": config.title.append(val)
            case "body": config.body.append(val)
            case "author": config.author.append(val)
            case "date": config.date.append(val)
            case "strip": config.strip.append(val)
            case "strip_id_or_class": config.stripIdOrClass.append(val)
            case "strip_image_src": config.stripImageSrc.append(val)
            case "single_page_link": config.singlePageLink.append(val)
            case "single_page_link_in_feed": config.singlePageLinkInFeed.append(val)
            case "next_page_link": config.nextPageLink.append(val)
            case "native_ad_clue": config.nativeAdClue.append(val)
            case "test_url": config.testUrl.append(val)
            case "find_string": config.findString.append(val)
            case "replace_string": config.replaceString.append(val)
            case "http_header":
                // PORT NOTE: PHP includes http_header in the multi-statement list and
                // array_push()es onto the associative array, creating a meaningless
                // numeric key. Bare `http_header:` lines are dropped here; use the
                // `http_header(name): value` form instead.
                break
            // check for single statement commands that evaluate to true or false
            case "tidy": config.tidy = (val == "yes")
            case "prune": config.prune = (val == "yes")
            case "autodetect_on_failure": config.autodetectOnFailure = (val == "yes")
            case "insert_detected_image": config.insertDetectedImage = (val == "yes")
            // check for single statement commands stored as strings
            case "parser": config.parser = val
            // special treatment for test_contains
            case "test_contains": config.addTestContains(val)
            // special treatment for if_page_contains
            case "if_page_contains": config.addIfPageContainsCondition(val)
            default:
                // check for replace_string(find): replace
                if command.hasSuffix(")"),
                   let match = Preg.firstMatch("^([a-z0-9_]+)\\((.*?)\\)$", command, .caseInsensitive) {
                    if match[1] == "replace_string" {
                        config.findString.append(match[2])
                        config.replaceString.append(val)
                    } else if match[1] == "http_header" {
                        let header = phpTrim(match[2]).lowercased()
                        config.httpHeader[header] = val
                    }
                }
            }
        }
        return config
    }
}

/// Loader/cache for site config files, porting SiteConfig's static
/// set_config_path/build/build_from_file/add_to_cache/load_cached members to an
/// instance-configurable object (PHP kept these as class statics).
public final class SiteConfigStore {
    public var configPathCustom: String?
    public var configPathFallback: String?
    var configCache: [String: SiteConfig] = [:]

    public init(path: String?, fallback: String? = nil) {
        configPathCustom = path
        configPathFallback = fallback
    }

    /// Convenience: first directory is the primary (custom) folder, second (if
    /// present) is the fallback (standard) folder.
    public convenience init(directories: [String]) {
        self.init(path: directories.first, fallback: directories.count > 1 ? directories[1] : nil)
    }

    // PHP: SiteConfig::set_config_path($path, $fallback)
    public func setConfigPath(_ path: String?, fallback: String? = nil) {
        configPathCustom = path
        configPathFallback = fallback
    }

    // MARK: - Cache

    static func normalizeKey(_ key: String) -> String {
        var key = key.lowercased()
        if key.hasPrefix("www.") { key = String(key.dropFirst(4)) }
        return key
    }

    public func addToCache(_ key: String, _ config: SiteConfig) {
        let key = Self.normalizeKey(key)
        configCache[key] = config
        SiteConfig.debugLog("Cached site config with key \(key)")
    }

    public func loadCached(_ key: String) -> SiteConfig? {
        let key = Self.normalizeKey(key)
        if let cached = configCache[key] {
            SiteConfig.debugLog("... site config for \(key) already loaded in this request")
            return cached
        }
        return nil
    }

    public func isCached(_ key: String) -> Bool {
        configCache[Self.normalizeKey(key)] != nil
    }

    func loadCachedMerged(_ host: String, _ exactHostMatch: Bool) -> SiteConfig? {
        let key = exactHostMatch ? host + ".merged.ex" : host + ".merged"
        return loadCached(key)
    }

    // PORT NOTE: like PHP, a nil config caches an *empty* SiteConfig under the
    // merged key. PHP's build() returns false on the first miss but returns the
    // cached empty (truthy) object on subsequent calls; this port replicates
    // that quirk (first call nil, later calls the cached empty config). Callers
    // treat both the same way.
    func addToCacheMerged(_ host: String, _ exactHostMatch: Bool, _ config: SiteConfig?) {
        let key = exactHostMatch ? host + ".merged.ex" : host + ".merged"
        addToCache(key, config ?? SiteConfig())
    }

    // MARK: - Building

    // returns SiteConfig instance if an appropriate one is found, nil otherwise
    // if exactHostMatch is true, we will not look for wildcard config matches
    // by default if host is 'test.example.org' we will look for and load '.example.org.txt' if it exists
    public func build(_ host: String, exactHostMatch: Bool = false) -> SiteConfig? {
        var host = host.lowercased()
        if host.hasPrefix("www.") { host = String(host.dropFirst(4)) }
        let ltrimmed = String(host.drop(while: { $0 == "." })) // ltrim($host, '.')
        if host.isEmpty || host.utf8.count > 200 || !Preg.match(SiteConfig.hostnameRegex, ltrimmed) {
            return nil
        }
        // got a merged one?
        if let config = loadCachedMerged(host, exactHostMatch) {
            return config
        }
        // check for site configuration
        var tryHosts: [String] = [host]
        // should we look for wildcard matches
        if !exactHostMatch {
            let split = host.components(separatedBy: ".")
            if split.count > 1 {
                tryHosts.append("." + split.dropFirst().joined(separator: "."))
            }
        }

        // look for site config file in custom folder
        SiteConfig.debugLog(". looking for site config for \(host) in custom folder")
        var config: SiteConfig? = nil
        var configStd: SiteConfig? = nil
        for h in tryHosts {
            let hKey = h + ".custom"
            if let cached = loadCached(hKey) {
                config = cached
                break
            } else if let custom = configPathCustom,
                      FileManager.default.fileExists(atPath: "\(custom)/\(h).txt") {
                SiteConfig.debugLog("... found site config (\(h).txt)")
                config = buildFromFile("\(custom)/\(h).txt")
                break
            }
        }

        // if we found site config, process it
        // if autodetect on failure is off (on by default) we do not need to look
        // in secondary folder
        if let c = config, c.autodetectOnFailure(useDefault: true) == false {
            SiteConfig.debugLog("... autodetect on failure is disabled (no other site config files will be loaded)")
            addToCacheMerged(host, exactHostMatch, c)
            return c
        }

        // look for site config file in secondary folder
        if let fallback = configPathFallback {
            SiteConfig.debugLog(". looking for site config for \(host) in standard folder")
            for h in tryHosts {
                if let cached = loadCached(h) {
                    configStd = cached
                    break
                } else if FileManager.default.fileExists(atPath: "\(fallback)/\(h).txt") {
                    SiteConfig.debugLog("... found site config in standard folder (\(h).txt)")
                    configStd = buildFromFile("\(fallback)/\(h).txt")
                    break
                }
            }
        }

        // return nil if no config file found
        if config == nil && configStd == nil {
            SiteConfig.debugLog("... no site config match for \(host)")
            addToCacheMerged(host, exactHostMatch, nil)
            return nil
        }

        // final config handling
        let configFinal: SiteConfig
        if configStd == nil, let c = config {
            configFinal = c
        } else if let cs = configStd, let c = config {
            // merge with primary
            SiteConfig.debugLog(". merging config files")
            c.append(cs)
            configFinal = c
        } else {
            // return just secondary
            configFinal = configStd!
        }
        addToCacheMerged(host, exactHostMatch, configFinal)
        return configFinal
    }

    @discardableResult
    public func buildFromFile(_ path: String, cache: Bool = true) -> SiteConfig? {
        // PHP: basename($path, '.txt')
        var key = (path as NSString).lastPathComponent
        if key.hasSuffix(".txt") { key = String(key.dropLast(4)) }
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let configLines = contents.components(separatedBy: "\n")
        let config = SiteConfig.buildFromArray(configLines)
        if cache { addToCache(key, config) }
        return config
    }
}

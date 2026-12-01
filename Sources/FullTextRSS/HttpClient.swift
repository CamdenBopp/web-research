// SPDX-License-Identifier: AGPL-3.0-only
import Foundation
import HTMLDOM

// URLSession-based replacement for FiveFilters' HumbleHttpAgent
// (libraries/humble-http-agent/HumbleHttpAgent.php).
//
// Not a line-by-line port: the PHP class exists mainly to juggle three HTTP
// backends and parallel request pools, all of which URLSession subsumes.
// What is preserved:
// - default browser user agent + per-host-suffix user agent map lookup
//   (exact host, then '.'+domain with first label dropped);
// - default Referer (the old FTR Google referer) and Accept: */*;
// - manual redirect ceiling (maxRedirects, default 5), with the effective
//   URL after redirects reported back;
// - request timeout default of 15 seconds;
// - the small URL helpers: removeFragment, rewriteHashbangFragment
//   (#! -> _escaped_fragment_), the rewriteUrls substitution map,
//   validateURL, getMetaRefreshURL / getUglyURL / getRedirectURLfromHTML;
// - charset detection: Content-Type header, then <meta charset> /
//   <meta http-equiv="Content-Type"> / <?xml encoding?> sniffing in the
//   first 4KB, IANA name conversion, windows-1252 then lossy-UTF-8 fallback,
//   and UTF-8 BOM stripping.
//
// PORT NOTES:
// - gzip decoding is transparent in URLSession, so the PHP's manual
//   gzdecode() path has no equivalent here.
// - convertIdn() is not ported (needs an IDNA library; URLSession accepts
//   percent-encoded hosts and most feeds are ASCII-hosted).
// - the headerOnlyTypes/headerOnlyClues HEAD-request dance is not ported;
//   callers can inspect HttpResponse.contentType instead.
// - cookies are handled by the URLSession cookie storage (per client
//   instance, ephemeral), replacing the PHP CookieJar.
// - $userAgentMap defaults to empty, exactly like the PHP property
//   (makefulltextfeed.php's assignment from config is commented out
//   upstream).

public struct HttpResponse {
    public var data: Data
    /// Body decoded to a String using the charset from headers/meta,
    /// falling back to UTF-8 then windows-1252 then lossy UTF-8.
    public var body: String
    /// Final URL after redirects (PHP 'effective_url').
    public var effectiveURL: URL
    public var status: Int
    /// Lowercased MIME type without parameters (e.g. "text/html"), if any.
    public var contentType: String?
    /// Response headers, keys lowercased.
    public var headers: [String: String]
}

public final class HttpClient {
    // PHP class constants.
    public static let uaBrowser = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/60.0.3112.113 Safari/537.36"
    public static let uaPHP = "PHP/7.1"
    public static let refGoogle = "http://www.google.co.uk/url?sa=t&source=web&cd=1"

    /// Default User-Agent (PHP: $userAgentDefault = self::UA_BROWSER).
    public var userAgentDefault: String = HttpClient.uaBrowser
    /// Host-suffix -> User-Agent overrides. Keys are either a bare host
    /// ("example.org", matched with any leading "www." stripped) or a
    /// dot-prefixed suffix (".wikipedia.org", matched after dropping the
    /// host's first label).
    public var userAgentMap: [String: String] = [:]
    /// Substring-triggered URL rewrites, ordered ((find, [(search, replace)])),
    /// mirroring PHP's $rewriteUrls + config.php $options->rewrite_url.
    public var rewriteUrls: [(find: String, replacements: [(search: String, replace: String)])] = []
    /// Rewrite #! fragments to _escaped_fragment_= query strings.
    public var rewriteHashbangFragments = true
    /// Referer sent with every request; nil to disable.
    public var referer: String? = HttpClient.refGoogle
    public var requestTimeout: TimeInterval = 15
    public var maxRedirects = 5
    /// Default Accept header (PHP sent "Accept: */*").
    public var acceptDefault = "*/*"
    /// AJAX crawling triggers searched for by getUglyURL, as in the PHP.
    public var ajaxTriggers = [
        "<meta name='fragment' content='!'",
        "<meta name=\"fragment\" content=\"!\"",
        "<meta content='!' name='fragment'",
        "<meta content=\"!\" name=\"fragment\"",
    ]

    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.httpShouldSetCookies = true
        config.httpCookieAcceptPolicy = .always
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    // MARK: - Fetching

    /// Fetch a URL. Non-2xx statuses do not throw (as in the PHP, the
    /// response is returned with its status for the caller to inspect);
    /// only transport-level failures throw.
    public func get(_ url: URL, headers extraHeaders: [String: String] = [:]) async throws -> HttpResponse {
        var targetString = rewriteURLString(url.absoluteString)
        if rewriteHashbangFragments {
            targetString = rewriteHashbangFragment(targetString)
        }
        targetString = removeFragment(targetString)
        let target = URL(string: targetString) ?? url

        var request = URLRequest(url: target,
                                 cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: requestTimeout)
        request.setValue(acceptDefault, forHTTPHeaderField: "Accept")
        request.setValue(userAgent(for: target), forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let handler = RedirectHandler(maxRedirects: maxRedirects,
                                      userAgentMap: userAgentMap,
                                      userAgentDefault: userAgentDefault)
        let (data, response) = try await session.data(for: request, delegate: handler)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }

        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let k = key as? String, let v = value as? String {
                headers[k.lowercased()] = v
            }
        }
        let contentTypeHeader = headers["content-type"]
        let mime = contentTypeHeader.map {
            ($0.split(separator: ";", maxSplits: 1).first ?? "")
                .trimmingCharacters(in: .whitespaces).lowercased()
        }

        let cleanData = Self.strippingUTF8BOM(data)
        let body = Self.decodeBody(cleanData, contentTypeHeader: contentTypeHeader)

        return HttpResponse(
            data: cleanData,
            body: body,
            effectiveURL: http.url ?? target,
            status: http.statusCode,
            contentType: mime,
            headers: headers
        )
    }

    // MARK: - User-Agent selection (PHP getUserAgent)

    public func userAgent(for url: URL) -> String {
        Self.userAgent(forHost: url.host, map: userAgentMap, default: userAgentDefault)
    }

    static func userAgent(forHost rawHost: String?, map: [String: String], default defaultUA: String) -> String {
        guard var host = rawHost?.lowercased(), !host.isEmpty, !map.isEmpty else { return defaultUA }
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        var candidates = [host]
        let labels = host.split(separator: ".")
        if labels.count > 1 {
            candidates.append("." + labels.dropFirst().joined(separator: "."))
        }
        for candidate in candidates {
            if let ua = map[candidate] {
                return ua
            }
        }
        return defaultUA
    }

    // MARK: - URL helpers (ported from HumbleHttpAgent)

    /// PHP removeFragment: chop the URL at the first '#'.
    public func removeFragment(_ url: String) -> String {
        if let pos = url.firstIndex(of: "#") {
            return String(url[..<pos])
        }
        return url
    }

    /// PHP rewriteHashbangFragment: convert Google AJAX-crawling '#!'
    /// fragments into a _escaped_fragment_ query parameter.
    public func rewriteHashbangFragment(_ url: String) -> String {
        guard url.contains("#!") else { return url }
        guard var components = URLComponents(string: url),
              let fragment = components.fragment, fragment.hasPrefix("!") else { return url }
        components.fragment = nil
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "_escaped_fragment_", value: String(fragment.dropFirst())))
        components.queryItems = items
        return components.url?.absoluteString ?? url
    }

    /// PHP rewriteUrls: if the URL contains a 'find' key, apply that entry's
    /// search/replace pairs (first matching entry wins, in order).
    public func rewriteURLString(_ url: String) -> String {
        for entry in rewriteUrls where url.contains(entry.find) {
            var out = url
            for (search, replace) in entry.replacements {
                out = out.replacingOccurrences(of: search, with: replace)
            }
            return out
        }
        return url
    }

    /// PHP validateUrl: must be a parseable absolute http(s) URL.
    public static func validateURL(_ url: String) -> String? {
        guard Preg.match("^https?://", url, [.caseInsensitive]) else { return nil }
        guard let u = URL(string: url), let host = u.host, !host.isEmpty else { return nil }
        return url
    }

    /// PHP getRedirectURLfromHTML: meta-refresh target, else AJAX ugly URL.
    public func getRedirectURLfromHTML(url: URL, html: String) -> URL? {
        getMetaRefreshURL(url: url, html: html) ?? getUglyURL(url: url, html: html)
    }

    /// PHP getMetaRefreshURL. PORT NOTE: the PHP optionally ran site-config
    /// find/replace strings over the HTML first (via siteConfigBuilder);
    /// callers wanting that behaviour should pre-process the HTML.
    public func getMetaRefreshURL(url: URL, html: String) -> URL? {
        guard !html.isEmpty else { return nil }
        let pattern = "<meta http-equiv=[\"']?refresh[\"']? content=[\"']?[0-9];\\s*url=[\"']?([^\"'>]+)[\"']?"
        guard let match = Preg.firstMatch(pattern, html, [.caseInsensitive]),
              match.count > 1 else { return nil }
        let redirect = match[1].decodingHTMLEntities() // htmlspecialchars_decode, for Facebook
        if Preg.match("^https?://", redirect, [.caseInsensitive]) {
            return URL(string: redirect)
        }
        return URL(string: redirect, relativeTo: url)?.absoluteURL
    }

    /// PHP getUglyURL: if the page declares the AJAX crawling fragment meta
    /// tag, request the ?_escaped_fragment_= version.
    public func getUglyURL(url: URL, html: String) -> URL? {
        guard !html.isEmpty else { return nil }
        let haystack = html.lowercased()
        guard ajaxTriggers.contains(where: { haystack.contains($0.lowercased()) }) else { return nil }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        components.fragment = nil
        var items = components.queryItems ?? []
        items.append(URLQueryItem(name: "_escaped_fragment_", value: ""))
        components.queryItems = items
        return components.url
    }

    // MARK: - Charset detection / body decoding

    static func strippingUTF8BOM(_ data: Data) -> Data {
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.startIndex + 1] == 0xBB,
           data[data.startIndex + 2] == 0xBF {
            return Data(data.dropFirst(3))
        }
        return data
    }

    /// Decode a response body: charset= from the Content-Type header; if
    /// absent, sniff <meta charset> / <meta http-equiv="Content-Type"> /
    /// <?xml encoding?> in the first 4KB; convert via the IANA charset
    /// tables; fall back to strict UTF-8, then windows-1252, then lossy
    /// UTF-8.
    public static func decodeBody(_ data: Data, contentTypeHeader: String?) -> String {
        var data = strippingUTF8BOM(data)

        // UTF-16 BOMs: let String's UTF-16 decoder handle them directly.
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if (b0 == 0xFE && b1 == 0xFF) || (b0 == 0xFF && b1 == 0xFE) {
                if let s = String(data: data, encoding: .utf16) { return s }
            }
        }

        var charset: String?
        if let header = contentTypeHeader,
           let m = Preg.firstMatch("charset=[\"']?([a-zA-Z0-9_.:-]+)", header, [.caseInsensitive]),
           m.count > 1 {
            charset = m[1]
        }
        if charset == nil {
            // Sniff the first 4KB for an HTML meta charset or XML declaration.
            let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
            if let m = Preg.firstMatch("<meta[^>]+charset\\s*=\\s*[\"']?([a-zA-Z0-9_.:-]+)", prefix, [.caseInsensitive]),
               m.count > 1 {
                charset = m[1]
            } else if let m = Preg.firstMatch("<\\?xml[^>]+encoding\\s*=\\s*[\"']([a-zA-Z0-9_.:-]+)[\"']", prefix, [.caseInsensitive]),
                      m.count > 1 {
                charset = m[1]
            }
        }

        if let charset, let encoding = encoding(fromIANACharset: charset) {
            if let s = String(data: data, encoding: encoding) {
                return s
            }
            // Declared charset lied; strip a stray BOM and fall through.
            data = strippingUTF8BOM(data)
        }
        if let s = String(data: data, encoding: .utf8) {
            return s
        }
        if let s = String(data: data, encoding: .windowsCP1252) {
            return s
        }
        return String(decoding: data, as: UTF8.self) // lossy
    }

    /// IANA charset name -> String.Encoding via CoreFoundation.
    static func encoding(fromIANACharset name: String) -> String.Encoding? {
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String.Encoding(rawValue: nsEncoding)
    }
}

// MARK: - Redirect ceiling + per-host UA on redirect hops

private final class RedirectHandler: NSObject, URLSessionTaskDelegate {
    private let maxRedirects: Int
    private let userAgentMap: [String: String]
    private let userAgentDefault: String
    private var redirectCount = 0

    init(maxRedirects: Int, userAgentMap: [String: String], userAgentDefault: String) {
        self.maxRedirects = maxRedirects
        self.userAgentMap = userAgentMap
        self.userAgentDefault = userAgentDefault
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirectCount += 1
        if redirectCount > maxRedirects {
            // Stop following: the 3xx response itself is returned, matching
            // the PHP agent giving up after maxRedirects.
            completionHandler(nil)
            return
        }
        var next = request
        // Strip fragments introduced by Location headers, and re-select the
        // user agent for the new host (the PHP rebuilt headers per hop).
        if let url = next.url, url.fragment != nil,
           var components = URLComponents(url: url, resolvingAgainstBaseURL: true) {
            components.fragment = nil
            if let cleaned = components.url {
                next.url = cleaned
            }
        }
        if let url = next.url {
            next.setValue(HttpClient.userAgent(forHost: url.host,
                                               map: userAgentMap,
                                               default: userAgentDefault),
                          forHTTPHeaderField: "User-Agent")
        }
        completionHandler(next)
    }
}

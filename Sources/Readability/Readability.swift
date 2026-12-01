// SPDX-License-Identifier: Apache-2.0
import Foundation
import HTMLDOM

// Foundation exports its own XMLNode/XMLElement (NSXML*), so alias internally
// and spell HTMLDOM types fully in public signatures.
typealias DOMNode = HTMLDOM.XMLNode
typealias DOMElement = HTMLDOM.XMLElement

/// Arc90's Readability, ported to Swift from the FiveFilters PHP port
/// (libraries/readability/Readability.php, "1.7.1-without-multi-page",
/// itself based on readability.js 1.7.1). Apache License 2.0.
///
/// PORT NOTES vs the PHP original:
/// - The parser argument is gone: libxml2 (the same parser behind PHP's
///   DOMDocument) is always used; the html5lib/Gumbo branches are dropped.
/// - PHP `init()` is `initialize()` here (init is reserved in Swift).
/// - The `readability` scoring attribute stays a DOM attribute (as in PHP),
///   accessed through typed helpers that reproduce PHP's (int) string casts.
/// - PHP's live NodeLists are emulated with an explicit document-order walk
///   in grabArticle (removal skips the subtree, replacement revisits the new
///   node), and with snapshot arrays elsewhere, which PHP's reverse-iteration
///   patterns are equivalent to.
/// - strlen() is byte count in PHP, so lengths use String.utf8.count.
public final class Readability {
    public let version = "1.7.1-without-multi-page"
    public var convertLinksToFootnotes = false
    public var revertForcedParagraphElements = true
    public var articleTitle: HTMLDOM.XMLElement?
    public var articleContent: HTMLDOM.XMLElement?
    public var dom: HTMLDocument
    public var url: String? // optional - URL where HTML was retrieved
    public var debug = false
    public var lightClean = true // preserves more content (experimental) added 2012-09-19
    var body: HTMLDOM.XMLElement?
    var bodyCache: String? // Cache the body HTML in case we need to re-use it later
    var flags = 7 // 1 | 2 | 4 — start with all flags set.
    var success = false // indicates whether we were able to extract or not

    /* constants */
    public static let FLAG_STRIP_UNLIKELYS = 1
    public static let FLAG_WEIGHT_CLASSES = 2
    public static let FLAG_CLEAN_CONDITIONALLY = 4

    /// All of the regular expressions in use within readability.
    enum RE {
        static let unlikelyCandidates = "combx|comment|community|disqus|extra|foot|header|menu|remark|rss|shoutbox|sidebar|sponsor|ad-break|agegate|pagination|pager|popup"
        static let okMaybeItsACandidate = "and|article|body|column|main|shadow"
        static let positive = "article|body|content|entry|hentry|main|page|attachment|pagination|post|text|blog|story"
        static let negative = "combx|comment|com-|contact|foot|footer|_nav|footnote|masthead|media|meta|outbrain|promo|related|scroll|shoutbox|sidebar|sponsor|shopping|tags|tool|widget"
        static let divToPElements = "<(a|blockquote|dl|div|img|ol|p|pre|table|ul)"
        static let replaceBrs = "(<br[^>]*>[ \\n\\r\\t]*){2,}"
        static let replaceFonts = "<(/?)font[^>]*>"
        static let normalize = "\\s{2,}"
        static let killBreaks = "(<br\\s*/?>(\\s|&nbsp;?)*){1,}"
        static let video = "//(player\\.|www\\.)?(youtube\\.com|vimeo\\.com|viddler\\.com|soundcloud\\.com|twitch\\.tv|openload\\.co)"
        static let skipFootnoteLink = "^\\s*(\\[?[a-z0-9]{1,2}\\]?|^|edit|citation needed)\\s*$"
    }

    /// Create instance of Readability
    /// - Parameters:
    ///   - html: UTF-8 encoded string
    ///   - url: (optional) URL associated with HTML (used for footnotes)
    public init(html rawHTML: String, url: String? = nil) {
        self.url = url
        /* Turn all double <br>s into <p>s */
        // Byte scanners equal to preg_replace with RE.replaceBrs / RE.replaceFonts.
        var html = MarkupRewrite.replaceBrRuns(rawHTML)
        html = MarkupRewrite.replaceFontTags(html)
        if html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            html = "<html></html>"
        }
        self.dom = HTMLDocument.parse(html: html, url: url)
    }

    /// Get article title element
    public func getTitle() -> HTMLDOM.XMLElement? {
        articleTitle
    }

    /// Get article content element
    public func getContent() -> HTMLDOM.XMLElement? {
        articleContent
    }

    /// Runs readability (PHP init()).
    ///
    /// Workflow:
    ///  1. Prep the document by removing script tags, css, etc.
    ///  2. Build readability's DOM tree.
    ///  3. Grab the article content from the current dom tree.
    ///  4. Replace the current DOM tree with the new one.
    ///  5. Read peacefully.
    ///
    /// - Returns: true if we found content, false otherwise
    @discardableResult
    public func initialize() -> Bool {
        guard dom.documentElement != nil else { return false }
        removeScripts(dom)

        // Assume successful outcome
        success = true

        if let bodyElem = dom.getElementsByTagName("body").first {
            if bodyCache == nil {
                bodyCache = bodyElem.innerHTML
            }
            if body == nil {
                body = bodyElem
            }
        }

        prepDocument()

        /* Build readability's DOM tree */
        let overlay = dom.createElement("div")
        let innerDiv = dom.createElement("div")
        let articleTitle = getArticleTitle()
        var articleContent = grabArticle(nil)

        if articleContent == nil {
            success = false
            let fallback = dom.createElement("div")
            fallback.setAttribute("id", "readability-content")
            fallback.innerHTML = "<p>Sorry, Readability was unable to parse this page for content.</p>"
            articleContent = fallback
        }

        overlay.setAttribute("id", "readOverlay")
        innerDiv.setAttribute("id", "readInner")

        /* Glue the structure of our document together. */
        innerDiv.appendChild(articleTitle)
        innerDiv.appendChild(articleContent!)
        overlay.appendChild(innerDiv)

        /* Clear the old HTML, insert the new content. */
        if let body {
            body.innerHTML = ""
            body.appendChild(overlay)
            body.removeAttribute("style")
        }

        postProcessContent(articleContent!)

        // Set title and content instance variables
        self.articleTitle = articleTitle
        self.articleContent = articleContent

        return success
    }

    /// Debug
    func dbg(_ msg: @autoclosure () -> String) {
        if debug {
            FileHandle.standardError.write(Data(("* " + msg() + "\n").utf8))
        }
    }

    /// Run any post-process modifications to article content as necessary.
    public func postProcessContent(_ articleContent: HTMLDOM.XMLElement) {
        if convertLinksToFootnotes && !Preg.match("wikipedia\\.org", url ?? "") {
            addFootnotes(articleContent)
        }
    }

    /// Get the article title as an H1.
    func getArticleTitle() -> DOMElement {
        var curTitle = ""
        var origTitle = ""

        if let titleElem = dom.getElementsByTagName("title").first {
            origTitle = getInnerText(titleElem)
            curTitle = origTitle
        }

        if Preg.match(" [\\|\\-] ", curTitle) {
            curTitle = Preg.replace("(.*)[\\|\\-] .*", "$1", origTitle, [.caseInsensitive])
            if curTitle.components(separatedBy: " ").count < 3 {
                curTitle = Preg.replace("[^\\|\\-]*[\\|\\-](.*)", "$1", origTitle, [.caseInsensitive])
            }
        } else if curTitle.contains(": ") {
            curTitle = Preg.replace(".*:(.*)", "$1", origTitle, [.caseInsensitive])
            if curTitle.components(separatedBy: " ").count < 3 {
                curTitle = Preg.replace("[^:]*[:](.*)", "$1", origTitle, [.caseInsensitive])
            }
        } else if curTitle.utf8.count > 150 || curTitle.utf8.count < 15 {
            let hOnes = dom.getElementsByTagName("h1")
            if hOnes.count == 1 {
                curTitle = getInnerText(hOnes[0])
            }
        }

        curTitle = curTitle.trimmingCharacters(in: .whitespacesAndNewlines)

        if curTitle.components(separatedBy: " ").count <= 4 {
            curTitle = origTitle
        }

        let articleTitle = dom.createElement("h1")
        articleTitle.innerHTML = curTitle
        return articleTitle
    }

    /// Prepare the HTML document for readability to scrape it.
    /// This includes things like stripping javascript, CSS, and handling terrible markup.
    func prepDocument() {
        /*
         * In some cases a body element can't be found (if the HTML is totally hosed for example),
         * so we create a new body node and append it to the document.
         */
        if body == nil {
            let newBody = dom.createElement("body")
            dom.documentElement?.appendChild(newBody)
            body = newBody
        }
        body?.setAttribute("id", "readabilityBody")

        /* Remove all style tags in head */
        for styleTag in dom.getElementsByTagName("style").reversed() {
            styleTag.remove()
        }

        /* Double br's were turned into p's in the constructor, when we had raw HTML. */
    }

    /// For easier reading, convert this document to have footnotes at the bottom rather than inline links.
    /// @see http://www.roughtype.com/archives/2010/05/experiments_in.php
    public func addFootnotes(_ articleContent: HTMLDOM.XMLElement) {
        let footnotesWrapper = dom.createElement("div")
        footnotesWrapper.setAttribute("id", "readability-footnotes")
        footnotesWrapper.innerHTML = "<h3>References</h3>"

        let articleFootnotes = dom.createElement("ol")
        articleFootnotes.setAttribute("id", "readability-footnotes-list")
        footnotesWrapper.appendChild(articleFootnotes)

        var linkCount = 0
        for articleLink in articleContent.getElementsByTagName("a") {
            guard let footnoteLink = articleLink.cloneNode(deep: true) as? DOMElement else { continue }
            let refLink = dom.createElement("a")
            let footnote = dom.createElement("li")
            var linkDomain = URL(string: footnoteLink.getAttribute("href"))?.host
            if linkDomain == nil, let url { linkDomain = URL(string: url)?.host }
            let linkText = getInnerText(articleLink)

            if articleLink.getAttribute("class").contains("readability-DoNotFootnote")
                || Preg.match(RE.skipFootnoteLink, linkText, [.caseInsensitive]) {
                continue
            }

            linkCount += 1

            /* Add a superscript reference after the article link */
            refLink.setAttribute("href", "#readabilityFootnoteLink-\(linkCount)")
            refLink.innerHTML = "<small><sup>[\(linkCount)]</sup></small>"
            refLink.setAttribute("class", "readability-DoNotFootnote")
            refLink.setAttribute("style", "color: inherit;")

            if let parent = articleLink.parentNode {
                if parent.lastChild?.isSameNode(articleLink) == true {
                    parent.appendChild(refLink)
                } else {
                    parent.insertBefore(refLink, articleLink.nextSibling)
                }
            }

            articleLink.setAttribute("style", "color: inherit; text-decoration: none;")
            articleLink.setAttribute("name", "readabilityLink-\(linkCount)")

            footnote.innerHTML = "<small><sup><a href=\"#readabilityLink-\(linkCount)\" title=\"Jump to Link in Article\">^</a></sup></small> "

            footnoteLink.innerHTML = footnoteLink.getAttribute("title") != "" ? footnoteLink.getAttribute("title") : linkText
            footnoteLink.setAttribute("name", "readabilityFootnoteLink-\(linkCount)")

            footnote.appendChild(footnoteLink)
            if let linkDomain {
                footnote.innerHTML = footnote.innerHTML + "<small> (\(linkDomain))</small>"
            }

            articleFootnotes.appendChild(footnote)
        }

        if linkCount > 0 {
            articleContent.appendChild(footnotesWrapper)
        }
    }

    /// Reverts P elements with class 'readability-styled'
    /// to text nodes - which is what they were before.
    func revertReadabilityStyledElements(_ articleContent: DOMElement) {
        let xpath = XPath(document: articleContent.ownerDocument)
        let elems = xpath.query(".//p[@class=\"readability-styled\"]", articleContent)
        for e in elems.reversed() {
            e.parentNode?.replaceChild(articleContent.ownerDocument.createTextNode(e.textContent), e)
        }
    }

    /// Prepare the article node for display. Clean out any inline styles,
    /// iframes, forms, strip extraneous <p> tags, etc.
    public func prepArticle(_ articleContent: HTMLDOM.XMLElement) {
        cleanStyles(articleContent)
        killBreaks(articleContent)
        if revertForcedParagraphElements {
            revertReadabilityStyledElements(articleContent)
        }

        /* Clean out junk from the article content */
        cleanConditionally(articleContent, "form")
        clean(articleContent, "object")
        clean(articleContent, "h1")

        /*
         * If there is only one h2, they are probably using it
         * as a header and not a subheader, so remove it since we already have a header.
         */
        if !lightClean && articleContent.getElementsByTagName("h2").count == 1 {
            clean(articleContent, "h2")
        }
        clean(articleContent, "iframe")

        cleanHeaders(articleContent)

        /* Do these last as the previous stuff may have removed junk that will affect these */
        cleanConditionally(articleContent, "table")
        cleanConditionally(articleContent, "ul")
        cleanConditionally(articleContent, "div")

        /* Remove extra paragraphs */
        for paragraph in articleContent.getElementsByTagName("p").reversed() {
            let imgCount = paragraph.getElementsByTagName("img").count
            let embedCount = paragraph.getElementsByTagName("embed").count
            let objectCount = paragraph.getElementsByTagName("object").count
            let iframeCount = paragraph.getElementsByTagName("iframe").count

            if imgCount == 0 && embedCount == 0 && objectCount == 0 && iframeCount == 0
                && getInnerText(paragraph, normalizeSpaces: false).isEmpty {
                paragraph.remove()
            }
        }

        articleContent.innerHTML = Preg.replace("<br[^>]*>\\s*<p", "<p", articleContent.innerHTML, [.caseInsensitive])
    }

    // MARK: - Scoring

    /// PHP stored the content score in a `readability` attribute node and
    /// mutated `->value` in place; these helpers reproduce that, including
    /// PHP's (int) casts on the string value.
    func getScore(_ node: DOMElement) -> Double {
        Double(node.getAttribute("readability")) ?? 0
    }

    func setScore(_ node: DOMElement, _ value: Double) {
        node.setAttribute("readability", String(value))
    }

    /// PHP `(int)$node->getAttribute('readability')` — truncating cast.
    func intScore(_ node: DOMElement) -> Int {
        Int(Double(node.getAttribute("readability")) ?? 0)
    }

    /// Initialize a node with the readability object. Also checks the
    /// className/id for special names to add to its score.
    func initializeNode(_ node: DOMElement) {
        var score = 0.0
        switch node.tagName.uppercased() {
        case "DIV":
            score += 5
        case "PRE", "TD", "BLOCKQUOTE":
            score += 3
        case "ADDRESS", "OL", "UL", "DL", "DD", "DT", "LI", "FORM":
            score -= 3
        case "H1", "H2", "H3", "H4", "H5", "H6", "TH":
            score -= 5
        default:
            break
        }
        score += Double(getClassWeight(node))
        setScore(node, score)
    }

    // MARK: - grabArticle

    /// Emulation of PHP's live `getElementsByTagName('*')` traversal: the
    /// next element in document order, optionally skipping the current
    /// node's subtree (as happens when the node has been removed).
    private func nextElement(after node: DOMNode, includeChildren: Bool, stopAt root: DOMNode?) -> DOMElement? {
        if includeChildren {
            var child = node.firstChild
            while let c = child {
                if let e = c as? DOMElement { return e }
                child = c.nextSibling
            }
        }
        var cur: DOMNode? = node
        while let c = cur {
            if let root, c == root { return nil }
            var sib = c.nextSibling
            while let s = sib {
                if let e = s as? DOMElement { return e }
                sib = s.nextSibling
            }
            cur = c.parentNode
        }
        return nil
    }

    /// grabArticle - Using a variety of metrics (content score, classname,
    /// element types), find the content that is most likely to be the stuff a
    /// user wants to read. Then return it wrapped up in a div.
    func grabArticle(_ page: DOMElement?) -> DOMElement? {
        let stripUnlikelyCandidates = flagIsActive(Self.FLAG_STRIP_UNLIKELYS)

        let root: DOMNode? = page ?? dom.documentElement
        var current: DOMElement?
        if let page {
            current = nextElement(after: page, includeChildren: true, stopAt: root)
        } else {
            current = dom.documentElement // '*' on the document includes <html>
        }

        /*
         * First, node prepping. Trash nodes that look cruddy (like ones with the class name "comment", etc),
         * and turn divs into P tags where they have been used inappropriately
         * (as in, where they contain no other block level elements.)
         */
        var nodesToScore: [DOMElement] = []
        while let node = current {
            let tagName = node.tagName.uppercased()

            /* Remove unlikely candidates */
            if stripUnlikelyCandidates {
                let unlikelyMatchString = node.getAttribute("class") + node.getAttribute("id")
                if Preg.match(RE.unlikelyCandidates, unlikelyMatchString, [.caseInsensitive])
                    && !Preg.match(RE.okMaybeItsACandidate, unlikelyMatchString, [.caseInsensitive])
                    && tagName != "BODY" {
                    dbg("Removing unlikely candidate - " + unlikelyMatchString)
                    let next = nextElement(after: node, includeChildren: false, stopAt: root)
                    node.remove()
                    current = next
                    continue
                }
            }

            if tagName == "P" || tagName == "TD" || tagName == "PRE" {
                nodesToScore.append(node)
            }

            /* Turn all divs that don't have children block level elements into p's */
            if tagName == "DIV" {
                if !Preg.match(RE.divToPElements, node.innerHTML, [.caseInsensitive]) {
                    let newNode = dom.createElement("p")
                    newNode.innerHTML = node.innerHTML
                    node.parentNode?.replaceChild(newNode, node)
                    // PHP appended the (now detached) old node; it is later
                    // skipped in scoring for having no parent. The new <p> is
                    // revisited next iteration, mirroring $nodeIndex--.
                    nodesToScore.append(node)
                    current = newNode
                    continue
                } else {
                    /* EXPERIMENTAL: replace bare text nodes with styled p's */
                    for childNode in node.childNodes where childNode.nodeType == .text {
                        let p = dom.createElement("p")
                        p.innerHTML = childNode.nodeValue ?? ""
                        p.setAttribute("style", "display: inline;")
                        p.setAttribute("class", "readability-styled")
                        childNode.parentNode?.replaceChild(p, childNode)
                    }
                }
            }

            current = nextElement(after: node, includeChildren: true, stopAt: root)
        }

        /*
         * Loop through all paragraphs, and assign a score to them based on how content-y they look.
         * Then add their score to their parent node.
         * A score is determined by things like number of commas, class names, etc.
         */
        var candidates: [DOMElement] = []
        for nodeToScore in nodesToScore {
            guard let parentNode = nodeToScore.parentNode as? DOMElement else { continue }
            let grandParentNode = parentNode.parentNode as? DOMElement
            let innerText = getInnerText(nodeToScore)

            /* If this paragraph is less than 25 characters, don't even count it. */
            if innerText.utf8.count < 25 { continue }

            /* Initialize readability data for the parent. */
            if !parentNode.hasAttribute("readability") {
                initializeNode(parentNode)
                candidates.append(parentNode)
            }

            /* Initialize readability data for the grandparent. */
            if let grandParentNode, !grandParentNode.hasAttribute("readability") {
                initializeNode(grandParentNode)
                candidates.append(grandParentNode)
            }

            var contentScore = 1.0 /* Add a point for the paragraph itself as a base. */

            /* Add points for any commas within this paragraph */
            contentScore += Double(innerText.components(separatedBy: ",").count)

            /* For every 100 characters in this paragraph, add another point. Up to 3 points. */
            contentScore += Double(min(innerText.utf8.count / 100, 3))

            /* Add the score to the parent. The grandparent gets half. */
            setScore(parentNode, getScore(parentNode) + contentScore)
            if let grandParentNode {
                setScore(grandParentNode, getScore(grandParentNode) + contentScore / 2)
            }
        }

        /*
         * After we've calculated scores, loop through all of the possible candidate nodes we found
         * and find the one with the highest score.
         */
        var topCandidate: DOMElement? = nil
        for candidate in candidates {
            /*
             * Scale the final candidates score based on link density. Good content should have a
             * relatively small link density (5% or less) and be mostly unaffected by this operation.
             */
            let scaled = getScore(candidate) * (1 - getLinkDensity(candidate))
            setScore(candidate, scaled)

            dbg("Candidate: \(candidate.tagName) (\(candidate.getAttribute("class")):\(candidate.getAttribute("id"))) with score \(scaled)")

            if topCandidate == nil || scaled > Double(intScore(topCandidate!)) {
                topCandidate = candidate
            }
        }

        /*
         * If we still have no top candidate, just use the body as a last resort.
         * We also have to copy the body node so it is something we can modify.
         */
        if topCandidate == nil || topCandidate!.tagName.uppercased() == "BODY" {
            let replacement = dom.createElement("div")
            if let page {
                replacement.innerHTML = page.innerHTML
                page.innerHTML = ""
                page.appendChild(replacement)
            } else if let docElem = dom.documentElement {
                replacement.innerHTML = docElem.innerHTML
                docElem.innerHTML = ""
                docElem.appendChild(replacement)
            }
            topCandidate = replacement
            initializeNode(replacement)
        }
        guard let topCandidate else { return nil }

        /*
         * Now that we have the top candidate, look through its siblings for content that might also be related.
         * Things like preambles, content split by ads that we removed, etc.
         */
        let articleContent = dom.createElement("div")
        articleContent.setAttribute("id", "readability-content")
        let siblingScoreThreshold = max(10.0, Double(intScore(topCandidate)) * 0.2)
        let siblingNodes = topCandidate.parentNode?.childNodes ?? [topCandidate as DOMNode]

        for siblingNode in siblingNodes {
            let siblingElement = siblingNode as? DOMElement
            var append = false

            dbg("Looking at sibling node: \(siblingNode.nodeName)"
                + (siblingElement?.hasAttribute("readability") == true
                    ? " with score " + siblingElement!.getAttribute("readability") : ""))

            if siblingNode == topCandidate {
                append = true
            }

            var contentBonus = 0.0
            /* Give a bonus if sibling nodes and top candidates have the same classname */
            if let se = siblingElement,
               se.getAttribute("class") == topCandidate.getAttribute("class"),
               topCandidate.getAttribute("class") != "" {
                contentBonus += Double(intScore(topCandidate)) * 0.2
            }

            if let se = siblingElement, se.hasAttribute("readability"),
               Double(intScore(se)) + contentBonus >= siblingScoreThreshold {
                append = true
            }

            if siblingNode.nodeName.uppercased() == "P", let se = siblingElement {
                let linkDensity = getLinkDensity(se)
                let nodeContent = getInnerText(se)
                let nodeLength = nodeContent.utf8.count

                if nodeLength > 80 && linkDensity < 0.25 {
                    append = true
                } else if nodeLength < 80 && linkDensity == 0 && Preg.match("\\.( |$)", nodeContent) {
                    append = true
                }
            }

            if append {
                dbg("Appending node: \(siblingNode.nodeName)")

                var nodeToAppend: DOMNode
                let sibNodeName = siblingNode.nodeName.uppercased()
                if sibNodeName != "DIV" && sibNodeName != "P" {
                    /*
                     * We have a node that isn't a common block level element, like a form or td tag.
                     * Turn it into a div so it doesn't get filtered out later by accident.
                     */
                    dbg("Altering siblingNode of \(sibNodeName) to div.")
                    let div = dom.createElement("div")
                    div.setAttribute("id", siblingElement?.getAttribute("id") ?? "")
                    div.innerHTML = siblingElement?.innerHTML ?? ""
                    nodeToAppend = div
                } else {
                    nodeToAppend = siblingNode
                }

                /* To ensure a node does not interfere with readability styles, remove its classnames */
                (nodeToAppend as? DOMElement)?.removeAttribute("class")

                /* Append sibling (this moves the node when it was already in the tree). */
                articleContent.appendChild(nodeToAppend)
            }
        }

        /* So we have all of the content that we need. Now we clean it up for presentation. */
        prepArticle(articleContent)

        /*
         * Now that we've gone through the full algorithm, check to see if we got any meaningful content.
         * If we didn't, we may need to re-run grabArticle with different flags set. This gives us a higher
         * likelihood of finding the content, and the sieve approach gives us a higher likelihood of
         * finding the -right- content.
         */
        if getInnerText(articleContent, normalizeSpaces: false).utf8.count < 250 {
            body?.innerHTML = bodyCache ?? ""

            if flagIsActive(Self.FLAG_STRIP_UNLIKELYS) {
                removeFlag(Self.FLAG_STRIP_UNLIKELYS)
                return grabArticle(body)
            } else if flagIsActive(Self.FLAG_WEIGHT_CLASSES) {
                removeFlag(Self.FLAG_WEIGHT_CLASSES)
                return grabArticle(body)
            } else if flagIsActive(Self.FLAG_CLEAN_CONDITIONALLY) {
                removeFlag(Self.FLAG_CLEAN_CONDITIONALLY)
                return grabArticle(body)
            } else {
                return nil
            }
        }

        return articleContent
    }

    // MARK: - Cleaning helpers

    /// Remove script tags from the document.
    public func removeScripts(_ doc: HTMLDocument) {
        for script in doc.getElementsByTagName("script").reversed() {
            script.remove()
        }
    }

    /// Get the inner text of a node.
    /// This also strips out any excess whitespace to be found.
    public func getInnerText(_ e: HTMLDOM.XMLNode, normalizeSpaces: Bool = true) -> String {
        let textContent = e.textContent
        if textContent.isEmpty { return "" }
        let trimmed = textContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizeSpaces {
            return Preg.replace(RE.normalize, " ", trimmed)
        }
        return trimmed
    }

    /// Get the number of times a string appears in the node's text.
    public func getCharCount(_ e: HTMLDOM.XMLElement, _ s: String = ",") -> Int {
        getInnerText(e).components(separatedBy: s).count - 1
    }

    /// Remove the style attribute from every element under `e`.
    public func cleanStyles(_ e: HTMLDOM.XMLElement) {
        for elem in e.getElementsByTagName("*") {
            elem.removeAttribute("style")
        }
    }

    /// Get the density of links as a percentage of the content:
    /// the amount of text inside links divided by the total text in the node.
    public func getLinkDensity(_ e: HTMLDOM.XMLElement) -> Double {
        let textLength = getInnerText(e).utf8.count
        guard textLength > 0 else { return 0 }
        var linkLength = 0
        for link in e.getElementsByTagName("a") {
            linkLength += getInnerText(link).utf8.count
        }
        return Double(linkLength) / Double(textLength)
    }

    /// Get an element's class/id weight. Uses regular expressions to tell
    /// if this element looks good or bad.
    public func getClassWeight(_ e: HTMLDOM.XMLElement) -> Int {
        if !flagIsActive(Self.FLAG_WEIGHT_CLASSES) {
            return 0
        }

        var weight = 0

        /* Look for a special classname */
        let className = e.getAttribute("class")
        if !className.isEmpty {
            if Preg.match(RE.negative, className, [.caseInsensitive]) { weight -= 25 }
            if Preg.match(RE.positive, className, [.caseInsensitive]) { weight += 25 }
        }

        /* Look for a special ID */
        let idValue = e.getAttribute("id")
        if !idValue.isEmpty {
            if Preg.match(RE.negative, idValue, [.caseInsensitive]) { weight -= 25 }
            if Preg.match(RE.positive, idValue, [.caseInsensitive]) { weight += 25 }
        }

        return weight
    }

    /// Remove extraneous break tags from a node.
    public func killBreaks(_ node: HTMLDOM.XMLElement) {
        node.innerHTML = Preg.replace(RE.killBreaks, "<br />", node.innerHTML)
    }

    /// Clean a node of all elements of type "tag".
    /// (Unless it's a youtube/vimeo video. People love movies.)
    public func clean(_ e: HTMLDOM.XMLElement, _ tag: String) {
        let isEmbed = (tag == "iframe" || tag == "object" || tag == "embed")

        for target in e.getElementsByTagName(tag).reversed() {
            /* Allow youtube and vimeo videos through as people usually want to see those. */
            if isEmbed {
                var attributeValues = ""
                for attr in target.attributes {
                    attributeValues += attr.value + "|"
                }

                /* First, check the elements attributes to see if any of them contain youtube or vimeo */
                if Preg.match(RE.video, attributeValues, [.caseInsensitive]) {
                    continue
                }

                /* Then check the elements inside this element for the same. */
                if Preg.match(RE.video, target.innerHTML, [.caseInsensitive]) {
                    continue
                }
            }
            target.remove()
        }
    }

    /// Clean an element of all tags of type "tag" if they look fishy.
    /// "Fishy" is an algorithm based on content length, classnames,
    /// link density, number of images & embeds, etc.
    public func cleanConditionally(_ e: HTMLDOM.XMLElement, _ tag: String) {
        if !flagIsActive(Self.FLAG_CLEAN_CONDITIONALLY) {
            return
        }

        /*
         * Gather counts for other typical elements embedded within.
         * Traverse backwards so we can remove nodes at the same time without effecting the traversal.
         */
        for node in e.getElementsByTagName(tag).reversed() {
            let weight = getClassWeight(node)
            let contentScore = node.hasAttribute("readability") ? intScore(node) : 0

            dbg("Cleaning Conditionally \(node.tagName) (\(node.getAttribute("class")):\(node.getAttribute("id")))"
                + (node.hasAttribute("readability") ? " with score " + node.getAttribute("readability") : ""))

            if weight + contentScore < 0 {
                node.remove()
            } else if getCharCount(node, ",") < 10 {
                /*
                 * If there are not very many commas, and the number of
                 * non-paragraph elements is more than paragraphs or other ominous signs, remove the element.
                 */
                let p = node.getElementsByTagName("p").count
                let img = node.getElementsByTagName("img").count
                let li = node.getElementsByTagName("li").count - 100
                let input = node.getElementsByTagName("input").count
                let a = node.getElementsByTagName("a").count

                var embedCount = 0
                for embed in node.getElementsByTagName("embed") {
                    if Preg.match(RE.video, embed.getAttribute("src"), [.caseInsensitive]) {
                        embedCount += 1
                    }
                }
                for embed in node.getElementsByTagName("iframe") {
                    if Preg.match(RE.video, embed.getAttribute("src"), [.caseInsensitive]) {
                        embedCount += 1
                    }
                }

                let linkDensity = getLinkDensity(node)
                let contentLength = getInnerText(node).utf8.count
                var toRemove = false

                if lightClean {
                    dbg("Light clean...")
                    if img > p && img > 4 {
                        dbg(" more than 4 images and more image elements than paragraph elements")
                        toRemove = true
                    } else if li > p && tag != "ul" && tag != "ol" {
                        dbg(" too many <li> elements, and parent is not <ul> or <ol>")
                        toRemove = true
                    } else if input > p / 3 {
                        dbg(" too many <input> elements")
                        toRemove = true
                    } else if contentLength < 10 && (embedCount == 0 && (img == 0 || img > 2)) {
                        dbg(" content length less than 10 chars, 0 embeds and either 0 images or more than 2 images")
                        toRemove = true
                    } else if weight < 25 && linkDensity > 0.2 {
                        dbg(" weight smaller than 25 and link density above 0.2")
                        toRemove = true
                    } else if a > 2 && (weight >= 25 && linkDensity > 0.5) {
                        dbg(" more than 2 links and weight above 25 but link density greater than 0.5")
                        toRemove = true
                    } else if embedCount > 3 {
                        dbg(" more than 3 embeds")
                        toRemove = true
                    }
                } else {
                    dbg("Standard clean...")
                    if img > p {
                        dbg(" more image elements than paragraph elements")
                        toRemove = true
                    } else if li > p && tag != "ul" && tag != "ol" {
                        dbg(" too many <li> elements, and parent is not <ul> or <ol>")
                        toRemove = true
                    } else if input > p / 3 {
                        dbg(" too many <input> elements")
                        toRemove = true
                    } else if contentLength < 25 && (img == 0 || img > 2) {
                        dbg(" content length less than 25 chars and 0 images, or more than 2 images")
                        toRemove = true
                    } else if weight < 25 && linkDensity > 0.2 {
                        dbg(" weight smaller than 25 and link density above 0.2")
                        toRemove = true
                    } else if weight >= 25 && linkDensity > 0.5 {
                        dbg(" weight above 25 but link density greater than 0.5")
                        toRemove = true
                    } else if (embedCount == 1 && contentLength < 75) || embedCount > 1 {
                        dbg(" 1 embed and content length smaller than 75 chars, or more than one embed")
                        toRemove = true
                    }
                }

                if toRemove {
                    node.remove()
                }
            }
        }
    }

    /// Clean out spurious headers from an Element. Checks things like classnames and link density.
    public func cleanHeaders(_ e: HTMLDOM.XMLElement) {
        for headerIndex in 1..<3 {
            for header in e.getElementsByTagName("h\(headerIndex)").reversed() {
                if getClassWeight(header) < 0 || getLinkDensity(header) > 0.33 {
                    header.remove()
                }
            }
        }
    }

    // MARK: - Flags

    public func flagIsActive(_ flag: Int) -> Bool {
        (flags & flag) > 0
    }

    public func addFlag(_ flag: Int) {
        flags |= flag
    }

    public func removeFlag(_ flag: Int) {
        flags &= ~flag
    }
}

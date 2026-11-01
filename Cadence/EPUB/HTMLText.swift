import Foundation

/// Converts chapter XHTML into clean, readable plain text suitable for both
/// on-screen rendering and text-to-speech.
///
/// We deliberately avoid `NSAttributedString(html:)` here: it's main-thread-only,
/// slow over a whole book, and pulls in WebKit. A targeted strip that preserves
/// paragraph structure is faster and gives us predictable text the tokenizer and
/// speech engine agree on.
enum HTMLText {
    /// The scene-break marker (dinkus) we render where an EPUB had a `* * *`
    /// separator — often an image or a specially-classed paragraph.
    static let sceneBreak = "⁂"

    static func extract(from html: String) -> String {
        var s = html

        s = removeNonContent(from: s)

        // Preserve scene breaks BEFORE we strip tags. EPUBs mark them as an image
        // (`<img … alt="* * *"/>`), an `<hr>`, or a specially-classed empty
        // paragraph (class contains "dinkus"/"break"/"scene"/"asterism"). Replace
        // any of those with a standalone dinkus line so the separator survives.
        s = replaceSceneBreaks(in: s)

        // Turn block-level boundaries into paragraph breaks before stripping tags.
        let blockBreaks = ["</p>", "</div>", "</h1>", "</h2>", "</h3>", "</h4>",
                           "</h5>", "</h6>", "</li>"]
        for token in blockBreaks {
            s = s.replacingOccurrences(of: token, with: "\n\n", options: .caseInsensitive)
        }
        // A <br> is a line break INSIDE a paragraph (verse, addresses, signatures), not a paragraph
        // break: one "\n". Source indentation around it goes with it, so `<br/>\n   next` stays one
        // line break. (The reader and the sentence chunker both treat a lone "\n" as a soft break
        // and only a blank line as a paragraph break.)
        s = replace(pattern: "[ \\t]*(?:\\r?\\n[ \\t]*)?<br(?:\\s\(attributes))?/?>(?:[ \\t]*\\r?\\n)?[ \\t]*", in: s, with: "\n")

        // Remove all remaining tags.
        s = stripTags(s)

        // Decode named and numeric character references, once.
        s = HTMLEntities.decode(s)

        // Collapse runs of blank lines and trailing spaces into tidy paragraphs.
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The chapter's title: the first non-empty heading of the BODY in document order, whatever its level
    /// (`<h1>` to `<h6>`), else the `<title>`. Head/style/script are cut away first, so none of their text
    /// can be mistaken for a heading; the text has its tags removed, entities decoded and whitespace
    /// folded to single spaces.
    static func firstHeading(from html: String) -> String? {
        let body = removeNonContent(from: html)
        // Group 2 is the text; `\1` makes the close tag the same level as the open one.
        if let text = firstNonEmptyElementText(pattern: "<(h[1-6])(?:\\s\(attributes))?(?<!/)>(.*?)</\\1\\s*>",
                                               textGroup: 2, in: body) {
            return text
        }
        // The title lives in the head, so only comments (and script/style/CDATA) are cut here, never the head.
        return firstNonEmptyElementText(pattern: openTag("title") + "(.*?)</title\\s*>", textGroup: 1,
                                        in: removeNonContent(from: html, keepingHead: true))
    }

    private static func firstNonEmptyElementText(pattern: String, textGroup: Int, in html: String) -> String? {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let ns = html as NSString
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            var inner = ns.substring(with: m.range(at: textGroup))
            inner = replace(pattern: "<br(?:\\s\(attributes))?/?>", in: inner, with: " ")
            inner = stripTags(inner)
            inner = HTMLEntities.decode(inner)
            inner = replace(pattern: "\\s+", in: inner, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        return nil
    }

    /// Replace scene-break constructs with a wrapped dinkus paragraph
    /// (`\n\n⁂\n\n`) so the separator survives tag stripping and reads as its own
    /// centered line.
    private static func replaceSceneBreaks(in html: String) -> String {
        var s = html
        let marker = "\n\n\(sceneBreak)\n\n"

        // 1. A paragraph whose class marks a scene break (dinkus / scene break /
        //    asterism / section break). Class NAMES must match whole: Calibre
        //    editions class every body paragraph "pagebreak", and a substring
        //    match turned whole chapters into rows of ⁂. A separator with no text
        //    (an <img> or a few asterisks) becomes the dinkus; one that holds
        //    prose is the scene's first paragraph (Calibre's "break" class), so
        //    the dinkus goes before it and the prose is kept.
        let sceneClass = "class=\"(?:[^\"]*\\s)?(?:dinkus|asterism|scene[-_]?break|section[-_]?break|separator|break)(?:\\s[^\"]*)?\""
        // An empty-element `<p class="break"/>` is its own separator (matched first so the paragraph
        // pattern below can never run on from it into the next paragraph).
        s = replace(pattern: "<p(?=[\\s/>])\(attributes)\(sceneClass)\(attributes)/>", in: s, with: marker)
        s = replaceMatches(
            of: "<p(?=[\\s/>])\(attributes)\(sceneClass)\(attributes)(?<!/)>(.*?)</p\\s*>",
            in: s
        ) { whole, inner in
            let text = stripTags(inner)
            return text.contains(where: { $0.isLetter || $0.isNumber }) ? marker + whole : marker
        }

        // 2. Horizontal rules — a classic scene divider.
        s = s.replacingOccurrences(
            of: "<hr\(attributes)/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])

        // 3. A standalone break image by filename or an asterisk-y alt text.
        s = s.replacingOccurrences(
            of: "<img\(attributes)(?:src=\"[^\"]*(?:dinkus|asterism|break|divider|separator)[^\"]*\"|alt=\"[^\"]*\\*[^\"]*\")\(attributes)/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])

        return s
    }

    /// `replacingOccurrences` with a per-match transform: `transform` gets the
    /// whole match and its first capture group.
    private static func replaceMatches(of pattern: String, in s: String,
                                       transform: (String, String) -> String) -> String {
        rewrite(pattern: pattern, in: s) { match, ns in
            let inner = match.range(at: 1).location == NSNotFound ? "" : ns.substring(with: match.range(at: 1))
            return transform(ns.substring(with: match.range), inner)
        }
    }

    /// Replaces every match (case-insensitive, `.` matching newlines) with whatever `transform` returns.
    private static func rewrite(pattern: String, in s: String,
                                transform: (NSTextCheckingResult, NSString) -> String) -> String {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out += transform(m, ns)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// Cuts out everything that is not reading text: comments and the `<head>`, `<style>` and `<script>`
    /// elements, and unwraps CDATA sections to their (escaped) text. These routinely span many lines, so
    /// `.` must match a newline.
    ///
    /// ONE left-to-right scan with every construct as an alternative, so whichever starts first wins:
    /// a `<!--` inside a script is script text (the script is cut whole), and a `<script>` inside a
    /// comment is comment text. Cutting comments in a separate earlier pass paired a script's `<!--`
    /// with the next real `-->` and deleted the body text between them.
    ///
    /// `keepingHead` leaves `<head>` in place (its own style/script/comments are still cut), for the title
    /// search, which has to read the head but must not read a commented-out `<title>`.
    private static func removeNonContent(from html: String, keepingHead: Bool = false) -> String {
        let blocks = (keepingHead ? ["style", "script"] : ["head", "style", "script"]).map { openTag($0) + ".*?</\($0)\\s*>" }
        let pattern = (["<!--.*?-->"] + blocks + ["<!\\[CDATA\\[(.*?)\\]\\]>"]).map { "(?:\($0))" }.joined(separator: "|")
        return rewrite(pattern: pattern, in: html) { match, ns in
            // Only the CDATA alternative has a capture group. Its text is literal, so `&` and `<` are
            // escaped to survive the tag strip and the single entity-decode pass unchanged.
            let cdata = match.range(at: 1)
            guard cdata.location != NSNotFound else { return "" }
            return ns.substring(with: cdata)
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
        }
    }

    /// A quoted attribute value, quotes included. A `>` inside it does not end the tag (`title="a>b"`),
    /// but it cannot contain a `<`: XHTML requires `&lt;` there, and it stops a stray quote from pairing
    /// with the next tag's quote and running past that tag's `>` (which swallowed the text between).
    private static let quotedValue = #""[^"<]*"|'[^'<]*'"#

    /// An attribute list: quoted values are taken whole, so a `>` inside `title="a>b"` does not end the
    /// tag. An unbalanced quote does not match (the caller's fallback handles it).
    private static let attributes = "(?:\(quotedValue)|[^>\"'])*"

    /// An opening `<tag ...>` and nothing else: not `<header>` for "head", and not a self-closing
    /// `<script src="x"/>` (which has no end tag, so a lazy match would run on into the page).
    private static func openTag(_ tag: String) -> String { "<\(tag)(?:\\s\(attributes))?(?<!/)>" }

    /// Removes every tag. A `>` inside a quoted attribute does not end it. Whatever is still tag-shaped
    /// afterwards (a tag with an unbalanced quote) is removed up to its first `>`, as the extractor always
    /// did, so malformed markup never gets worse than before.
    private static func stripTags(_ s: String) -> String {
        let wholeTags = replace(pattern: "<(?:\(quotedValue)|[^>\"'])+>", in: s, with: "")
        return wholeTags.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
    }

    /// Regex replace, case-insensitive, `.` matching newlines. `with` is a literal (no `$n` templates).
    private static func replace(pattern: String, in s: String, with replacement: String) -> String {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return s }
        return re.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length),
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }
}

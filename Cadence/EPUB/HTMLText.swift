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
        s = replace(pattern: "[ \\t]*(?:\\r?\\n[ \\t]*)?<br(?:\\s[^>]*)?/?>(?:[ \\t]*\\r?\\n)?[ \\t]*", in: s, with: "\n")

        // Remove all remaining tags.
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode named and numeric character references, once.
        s = HTMLEntities.decode(s)

        // Collapse runs of blank lines and trailing spaces into tidy paragraphs.
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The chapter's title: the first non-empty `<h1>`, else `<h2>`, else `<h3>` of the BODY, else the
    /// `<title>`. Head/style/script are cut away first, so none of their text can be mistaken for a
    /// heading; the text has its tags removed, entities decoded and whitespace folded to single spaces.
    static func firstHeading(from html: String) -> String? {
        let body = removeNonContent(from: html)
        for tag in ["h1", "h2", "h3"] {
            if let text = firstNonEmptyElementText(tag: tag, in: body) { return text }
        }
        return firstNonEmptyElementText(tag: "title", in: html)
    }

    private static func firstNonEmptyElementText(tag: String, in html: String) -> String? {
        guard let re = try? NSRegularExpression(
            pattern: openTag(tag) + "(.*?)</\(tag)\\s*>", options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let ns = html as NSString
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            var inner = ns.substring(with: m.range(at: 1))
            inner = replace(pattern: "<br(?:\\s[^>]*)?/?>", in: inner, with: " ")
            inner = replace(pattern: "<[^>]+>", in: inner, with: "")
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
        s = replace(pattern: "<p(?=[\\s/>])[^>]*\(sceneClass)[^>]*/>", in: s, with: marker)
        s = replaceMatches(
            of: "<p(?=[\\s/>])[^>]*\(sceneClass)[^>]*(?<!/)>(.*?)</p\\s*>",
            in: s
        ) { whole, inner in
            let text = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return text.contains(where: { $0.isLetter || $0.isNumber }) ? marker + whole : marker
        }

        // 2. Horizontal rules — a classic scene divider.
        s = s.replacingOccurrences(
            of: "<hr[^>]*/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])

        // 3. A standalone break image by filename or an asterisk-y alt text.
        s = s.replacingOccurrences(
            of: "<img[^>]*(?:src=\"[^\"]*(?:dinkus|asterism|break|divider|separator)[^\"]*\"|alt=\"[^\"]*\\*[^\"]*\")[^>]*/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])

        return s
    }

    /// `replacingOccurrences` with a per-match transform: `transform` gets the
    /// whole match and its first capture group.
    private static func replaceMatches(of pattern: String, in s: String,
                                       transform: (String, String) -> String) -> String {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return s }
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let inner = m.range(at: 1).location == NSNotFound ? "" : ns.substring(with: m.range(at: 1))
            out += transform(ns.substring(with: m.range), inner)
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    /// Cuts out everything that is not reading text: comments and the `<head>`, `<style>` and `<script>`
    /// elements. These routinely span many lines, so `.` must match a newline.
    private static func removeNonContent(from html: String) -> String {
        var s = replace(pattern: "<!--.*?-->", in: html, with: "")
        for tag in ["head", "style", "script"] {
            s = replace(pattern: openTag(tag) + ".*?</\(tag)\\s*>", in: s, with: "")
        }
        return s
    }

    /// An opening `<tag ...>` and nothing else: not `<header>` for "head", and not a self-closing
    /// `<script src="x"/>` (which has no end tag, so a lazy match would run on into the page).
    private static func openTag(_ tag: String) -> String { "<\(tag)(?:\\s[^>]*)?(?<!/)>" }

    /// Regex replace, case-insensitive, `.` matching newlines. `with` is a literal (no `$n` templates).
    private static func replace(pattern: String, in s: String, with replacement: String) -> String {
        guard let re = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return s }
        return re.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length),
            withTemplate: NSRegularExpression.escapedTemplate(for: replacement))
    }
}

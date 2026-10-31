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

        // Drop entire <head>, <style>, <script> blocks.
        for tag in ["head", "style", "script"] {
            s = removeBlock(tag: tag, from: s)
        }

        // Preserve scene breaks BEFORE we strip tags. EPUBs mark them as an image
        // (`<img … alt="* * *"/>`), an `<hr>`, or a specially-classed empty
        // paragraph (class contains "dinkus"/"break"/"scene"/"asterism"). Replace
        // any of those with a standalone dinkus line so the separator survives.
        s = replaceSceneBreaks(in: s)

        // Turn block-level boundaries into paragraph breaks before stripping tags.
        let blockBreaks = ["</p>", "</div>", "</h1>", "</h2>", "</h3>", "</h4>",
                           "</h5>", "</h6>", "</li>", "<br>", "<br/>", "<br />"]
        for token in blockBreaks {
            s = s.replacingOccurrences(of: token, with: "\n\n", options: .caseInsensitive)
        }

        // Remove all remaining tags.
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)

        // Decode the common named/numeric entities.
        s = decodeEntities(s)

        // Collapse runs of blank lines and trailing spaces into tidy paragraphs.
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func firstHeading(from html: String) -> String? {
        for tag in ["h1", "h2", "h3", "title"] {
            if let m = html.range(of: "<\(tag)[^>]*>(.*?)</\(tag)>",
                                  options: [.regularExpression, .caseInsensitive]) {
                let inner = String(html[m])
                let text = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                let decoded = decodeEntities(text).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { return decoded }
            }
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
        s = replaceMatches(
            of: "<p[^>]*class=\"(?:[^\"]*\\s)?(?:dinkus|asterism|scene[-_]?break|section[-_]?break|separator|break)(?:\\s[^\"]*)?\"[^>]*>(.*?)</p>",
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
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return s }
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

    private static func removeBlock(tag: String, from s: String) -> String {
        s.replacingOccurrences(
            of: "<\(tag)[^>]*>.*?</\(tag)>",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        let named = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&apos;": "'", "&nbsp;": " ", "&mdash;": "—", "&ndash;": "–",
            "&hellip;": "…", "&lsquo;": "\u{2018}", "&rsquo;": "\u{2019}",
            "&ldquo;": "\u{201C}", "&rdquo;": "\u{201D}", "&#39;": "'"
        ]
        for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
        // Numeric entities &#NNN; and &#xHHH;
        out = decodeNumericEntities(out)
        return out
    }

    private static func decodeNumericEntities(_ s: String) -> String {
        guard s.contains("&#") else { return s }
        var result = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "&", let semi = s[i...].firstIndex(of: ";"),
               s.index(after: i) < s.endIndex, s[s.index(after: i)] == "#" {
                let entity = s[s.index(i, offsetBy: 2)..<semi]
                var scalarValue: UInt32?
                if entity.hasPrefix("x") || entity.hasPrefix("X") {
                    scalarValue = UInt32(entity.dropFirst(), radix: 16)
                } else {
                    scalarValue = UInt32(entity, radix: 10)
                }
                if let v = scalarValue, let scalar = Unicode.Scalar(v) {
                    result.append(Character(scalar))
                    i = s.index(after: semi)
                    continue
                }
            }
            result.append(s[i])
            i = s.index(after: i)
        }
        return result
    }
}

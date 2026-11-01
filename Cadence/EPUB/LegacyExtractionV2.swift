import Foundation

/// A FROZEN copy of the EPUB text extraction as it behaved after the TASK-007 fixes (the "v2" extractor)
/// and before the TASK-010 fixes (`>` inside an attribute, a comment inside a script, CDATA text,
/// `?query` and case-mismatched hrefs).
///
/// WHY THIS DUPLICATES `HTMLText` / `EPUBPath` / the chapter loop of `EPUBParser`: a book opened by the
/// TASK-007 build holds saved places that are word indices into THIS text. The TASK-010 extractor can
/// produce different text for some books, so those places must be moved from this text onto the new
/// one (`PositionMigration`, source version `.v2`). Same deliberate exception to "one home for the
/// rule" as `LegacyExtraction`: the two copies are SUPPOSED to differ, and this one must never be
/// "fixed". Delete it with `LegacyExtraction`, `PositionMigration` and the `ReadingSession.load()` hook
/// once every book in the field has been opened by a build newer than TASK-010.
///
/// Not copied, because TASK-010 does not change them and a change there needs a NEW version step
/// (a new frozen copy) instead of an edit: `HTMLEntities` (+ its table), `EPUBTextDecoding`,
/// `XMLScan.package` and `Tokenizer`.
enum LegacyExtractionV2 {
    /// The chapters the TASK-007 parser produces for this EPUB, as normalizable word lists.
    /// Empty when that parser would have failed (such a book never had a saved position).
    static func chapters(url: URL) -> [ChapterWords] {
        guard let zip = ZipArchive(url: url),
              let containerData = zip.data(for: "META-INF/container.xml"),
              let opfPath = XMLScan.attributeValue(in: containerData, element: "rootfile", attribute: "full-path"),
              let opfData = zip.data(for: opfPath) else { return [] }
        let opfDir = (opfPath as NSString).deletingLastPathComponent
        let package = XMLScan.package(in: opfData)

        var out: [ChapterWords] = []
        for ref in package.spine where ref.linear {
            guard let item = package.item(id: ref.idref),
                  let itemData = V2EPUBPath.data(in: zip, href: item.href, relativeTo: opfDir) else { continue }
            let plain = V2HTMLText.extract(from: EPUBTextDecoding.decode(itemData))
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            out.append(ChapterWords(sourceID: ref.idref, words: Tokenizer.tokenize(plain).map(\.text)))
        }
        return out
    }
}

/// The TASK-007 `HTMLText.extract` (and the helpers it uses), verbatim. See `LegacyExtractionV2`.
private enum V2HTMLText {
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

/// The TASK-007 `EPUBPath`, verbatim. See `LegacyExtractionV2`.
private enum V2EPUBPath {
    /// Candidate zip entry paths for `href`, best first (the decoded path, then the undecoded one for
    /// archives that really contain a literal `%`). Empty for hrefs that name no archive entry
    /// (empty, or an external URL such as `https://...`).
    static func candidates(for href: String, relativeTo opfDir: String) -> [String] {
        var raw = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = raw.firstIndex(of: "#") { raw = String(raw[..<hash]) }
        guard !raw.isEmpty, !hasScheme(raw) else { return [] }
        let decoded = raw.removingPercentEncoding ?? raw
        var out: [String] = []
        for path in [decoded, raw] {
            let normalized = normalize(path, relativeTo: opfDir)
            if !normalized.isEmpty, !out.contains(normalized) { out.append(normalized) }
        }
        return out
    }

    /// The bytes of the archive entry `href` names, or nil if there is none.
    static func data(in zip: ZipArchive, href: String, relativeTo opfDir: String) -> Data? {
        for path in candidates(for: href, relativeTo: opfDir) {
            if let data = zip.data(for: path) { return data }
        }
        return nil
    }

    /// Joins onto the OPF directory and folds `.` and `..` (a `..` at the archive root is dropped, as
    /// a URL resolver does). A leading `/` means the archive root.
    private static func normalize(_ path: String, relativeTo opfDir: String) -> String {
        var parts: [Substring] = path.hasPrefix("/") ? [] : opfDir.split(separator: "/")
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch segment {
            case ".": continue
            case "..": if !parts.isEmpty { parts.removeLast() }
            default: parts.append(segment)
            }
        }
        return parts.joined(separator: "/")
    }

    private static func hasScheme(_ s: String) -> Bool {
        guard let colon = s.firstIndex(of: ":"), colon != s.startIndex else { return false }
        let scheme = s[..<colon]
        guard let first = scheme.first, first.isASCII, first.isLetter else { return false }
        return scheme.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || "+-.".contains($0) }
    }
}

import Foundation

/// A FROZEN copy of the EPUB text extraction as it behaved before the TASK-007 fixes.
///
/// WHY THIS DUPLICATES `HTMLText` / `EPUBParser`: a saved reading position is a word index into the
/// text the OLD extractor produced. The fixed extractor produces different text (multi-line CSS no
/// longer leaks, chapters it used to drop now appear, `<br>` no longer splits paragraphs, ...), so the
/// only way to move a saved position onto the right word is to re-run the old extraction one last
/// time and compare it with the new one (`PositionMigration`). This is the one deliberate exception
/// to "one home for the rule": the two copies are SUPPOSED to differ, and this one must never be
/// "fixed". Delete this file, `PositionMigration` and the `ReadingSession.load()` hook together once
/// every book in the field has been opened by the fixed build.
///
/// The only change from the original is determinism: the original applied its 14-entity table in
/// Dictionary order (random per launch); here the order is fixed. It affects word counts only for
/// inputs like `&amp;lt;`, which the original decoded either way at random.
enum LegacyExtraction {
    /// The chapters the pre-fix parser would have produced for this EPUB, as normalizable word lists.
    /// Empty when the old parser would have failed (such a book never had a saved position).
    static func chapters(url: URL) -> [ChapterWords] {
        guard let zip = ZipArchive(url: url),
              let containerData = zip.data(for: "META-INF/container.xml"),
              let opfPath = XMLScan.attributeValue(in: containerData, element: "rootfile", attribute: "full-path"),
              let opfData = zip.data(for: opfPath) else { return [] }
        let opfDir = (opfPath as NSString).deletingLastPathComponent

        let package = XMLScan.package(in: opfData)
        // The original kept the LAST manifest item for a repeated id, and walked every itemref,
        // `linear="no"` included.
        var manifest: [String: ManifestItem] = [:]
        for item in package.manifest { manifest[item.id] = item }

        var out: [ChapterWords] = []
        for ref in package.spine {
            guard let item = manifest[ref.idref] else { continue }
            let href = opfDir.isEmpty ? item.href : (opfDir as NSString).appendingPathComponent(item.href)
            guard let data = zip.data(for: href) else { continue }
            let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
            let plain = LegacyHTMLText.extract(from: html)
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            out.append(ChapterWords(sourceID: ref.idref, words: Tokenizer.tokenize(plain).map(\.text)))
        }
        return out
    }
}

/// The pre-fix `HTMLText.extract`, verbatim apart from the fixed entity order. See `LegacyExtraction`.
private enum LegacyHTMLText {
    static let sceneBreak = "⁂"

    static func extract(from html: String) -> String {
        var s = html

        for tag in ["head", "style", "script"] {
            s = removeBlock(tag: tag, from: s)
        }
        s = replaceSceneBreaks(in: s)

        let blockBreaks = ["</p>", "</div>", "</h1>", "</h2>", "</h3>", "</h4>",
                           "</h5>", "</h6>", "</li>", "<br>", "<br/>", "<br />"]
        for token in blockBreaks {
            s = s.replacingOccurrences(of: token, with: "\n\n", options: .caseInsensitive)
        }
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = decodeEntities(s)
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceSceneBreaks(in html: String) -> String {
        var s = html
        let marker = "\n\n\(sceneBreak)\n\n"

        s = replaceMatches(
            of: "<p[^>]*class=\"(?:[^\"]*\\s)?(?:dinkus|asterism|scene[-_]?break|section[-_]?break|separator|break)(?:\\s[^\"]*)?\"[^>]*>(.*?)</p>",
            in: s
        ) { whole, inner in
            let text = inner.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return text.contains(where: { $0.isLetter || $0.isNumber }) ? marker + whole : marker
        }
        s = s.replacingOccurrences(
            of: "<hr[^>]*/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(
            of: "<img[^>]*(?:src=\"[^\"]*(?:dinkus|asterism|break|divider|separator)[^\"]*\"|alt=\"[^\"]*\\*[^\"]*\")[^>]*/?>",
            with: marker,
            options: [.regularExpression, .caseInsensitive])
        return s
    }

    private static func replaceMatches(of pattern: String, in s: String,
                                       transform: (String, String) -> String) -> String {
        // No dotMatchesLineSeparators: that is the original behavior being preserved.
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

    /// `.` does not match a newline here, so a multi-line block survives. Deliberate: see the file header.
    private static func removeBlock(tag: String, from s: String) -> String {
        s.replacingOccurrences(
            of: "<\(tag)[^>]*>.*?</\(tag)>",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    private static let named: [(String, String)] = [
        ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
        ("&apos;", "'"), ("&nbsp;", " "), ("&mdash;", "—"), ("&ndash;", "–"),
        ("&hellip;", "…"), ("&lsquo;", "\u{2018}"), ("&rsquo;", "\u{2019}"),
        ("&ldquo;", "\u{201C}"), ("&rdquo;", "\u{201D}"), ("&#39;", "'"),
        ("&amp;", "&")
    ]

    private static func decodeEntities(_ s: String) -> String {
        var out = s
        for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
        return decodeNumericEntities(out)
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

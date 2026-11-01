import Foundation

/// Resolves an href found in an EPUB (manifest item, cover) to the zip entry path it names.
/// The ONE home for this rule, used for chapters and the cover alike.
///
/// An EPUB href is a URL reference relative to the OPF file: it may carry a `#fragment`,
/// percent-escapes (`ch%201.xhtml`) and `.`/`..` segments (`../Text/ch1.xhtml`); a zip entry name
/// carries none of those. Order matters: the fragment is cut off BEFORE percent-decoding (so an
/// escaped `%23` in a file name survives as a literal `#`). A `?query` is cut the same way. An href
/// whose case differs from the archive entry (`Text/Ch1.xhtml` for `text/ch1.xhtml`) still resolves, as
/// a last resort after every exact name.
enum EPUBPath {
    /// Candidate zip entry paths for `href`, best first: the decoded path, then the undecoded one (for
    /// archives that really contain a literal `%`), each with the `?query` cut off; then the same two
    /// with the query kept (for the rare archive whose entry name really contains a `?`). Empty for
    /// hrefs that name no archive entry (empty, or an external URL such as `https://...`).
    static func candidates(for href: String, relativeTo opfDir: String) -> [String] {
        var raw = href.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hash = raw.firstIndex(of: "#") { raw = String(raw[..<hash]) }
        guard !raw.isEmpty, !hasScheme(raw) else { return [] }
        var variants = [raw]
        if let query = raw.firstIndex(of: "?") { variants.insert(String(raw[..<query]), at: 0) }
        var out: [String] = []
        for variant in variants {
            let decoded = variant.removingPercentEncoding ?? variant
            for path in [decoded, variant] {
                let normalized = normalize(path, relativeTo: opfDir)
                if !normalized.isEmpty, !out.contains(normalized) { out.append(normalized) }
            }
        }
        return out
    }

    /// The bytes of the archive entry `href` names, or nil if there is none.
    static func data(in zip: ZipArchive, href: String, relativeTo opfDir: String) -> Data? {
        let paths = candidates(for: href, relativeTo: opfDir)
        for path in paths {
            if let data = zip.data(for: path) { return data }
        }
        for path in paths {
            if let data = zip.dataIgnoringCase(for: path) { return data }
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

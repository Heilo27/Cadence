import Foundation

/// Parses an EPUB file at a URL into an `EPUBDocument`.
///
/// Flow (per the EPUB spec):
///   META-INF/container.xml  → path to the OPF package document
///   *.opf                   → metadata (title/author), manifest, spine order
///   spine items (XHTML)     → stripped to plain text + tokenized
enum EPUBParser {
    enum ParseError: Error, LocalizedError {
        case notAZip
        case missingContainer
        case missingOPF
        case noReadableContent

        var errorDescription: String? {
            switch self {
            case .notAZip: "This file isn't a valid EPUB archive."
            case .missingContainer: "The EPUB is missing its container manifest."
            case .missingOPF: "The EPUB package document couldn't be found."
            case .noReadableContent: "No readable text was found in this EPUB."
            }
        }
    }

    static func parse(url: URL) throws -> EPUBDocument {
        guard let zip = ZipArchive(url: url) else { throw ParseError.notAZip }

        // 1. container.xml → OPF path
        guard let containerData = zip.data(for: "META-INF/container.xml"),
              let opfPath = XMLScan.attributeValue(
                in: containerData, element: "rootfile", attribute: "full-path"
              ) else {
            throw ParseError.missingContainer
        }

        guard let opfData = zip.data(for: opfPath) else { throw ParseError.missingOPF }
        let opfDir = (opfPath as NSString).deletingLastPathComponent

        // 2. Metadata
        let title = XMLScan.elementText(in: opfData, element: "dc:title")
            ?? XMLScan.elementText(in: opfData, element: "title")
            ?? url.deletingPathExtension().lastPathComponent
        let author = XMLScan.elementText(in: opfData, element: "dc:creator")
            ?? XMLScan.elementText(in: opfData, element: "creator")
            ?? "Unknown Author"

        // A blank <dc:language/> means "no language", the same as no element: nil, never "".
        // (SpeechTuning.normalizedLanguage applies the same rule to books stored before this.)
        let language = [XMLScan.elementText(in: opfData, element: "dc:language"),
                        XMLScan.elementText(in: opfData, element: "language")]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        // 3. Manifest: id → href, and locate cover image
        let manifest = XMLScan.manifestItems(in: opfData)  // id -> (href, mediaType)
        let spineIDs = XMLScan.spineItemRefs(in: opfData)  // ordered idrefs

        // 4. Resolve spine → chapters
        var chapters: [Chapter] = []
        for (i, idref) in spineIDs.enumerated() {
            guard let item = manifest[idref] else { continue }
            let href = resolve(item.href, relativeTo: opfDir)
            guard let itemData = zip.data(for: href) else { continue }
            let html = String(data: itemData, encoding: .utf8)
                ?? String(data: itemData, encoding: .isoLatin1) ?? ""
            let plain = HTMLText.extract(from: html)
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let words = Tokenizer.tokenize(plain)
            let chapterTitle = HTMLText.firstHeading(from: html) ?? "Chapter \(i + 1)"
            chapters.append(Chapter(title: chapterTitle, plainText: plain, words: words))
        }

        guard !chapters.isEmpty else { throw ParseError.noReadableContent }

        // 5. Cover image (best effort)
        let coverData = findCover(zip: zip, opfData: opfData, opfDir: opfDir, manifest: manifest)

        return EPUBDocument(title: title, author: author, chapters: chapters, coverImageData: coverData,
                            language: language)
    }

    private static func resolve(_ href: String, relativeTo dir: String) -> String {
        if dir.isEmpty { return href }
        return (dir as NSString).appendingPathComponent(href)
    }

    private static func findCover(
        zip: ZipArchive,
        opfData: Data,
        opfDir: String,
        manifest: [String: (href: String, mediaType: String)]
    ) -> Data? {
        // Preferred: <meta name="cover" content="cover-id">
        if let coverID = XMLScan.metaCoverID(in: opfData),
           let item = manifest[coverID] {
            return zip.data(for: resolve(item.href, relativeTo: opfDir))
        }
        // Fallback: any manifest image whose id/href mentions "cover".
        if let item = manifest.values.first(where: {
            $0.mediaType.hasPrefix("image") && $0.href.lowercased().contains("cover")
        }) {
            return zip.data(for: resolve(item.href, relativeTo: opfDir))
        }
        // Last resort: first image in the manifest.
        if let item = manifest.values.first(where: { $0.mediaType.hasPrefix("image") }) {
            return zip.data(for: resolve(item.href, relativeTo: opfDir))
        }
        return nil
    }
}

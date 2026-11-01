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
        // Record when this extraction first ran, so books stored before it can be told apart from
        // books imported after it (see PositionMigration). Runs before any import creates a Book.
        PositionMigration.Marker.standard.stampIfNeeded()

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

        // 2. Metadata. A blank element is no value (`??` alone would keep "").
        // (`elementText` matches on the local name, so "dc:title" also finds a bare <title>.)
        let title = nonBlank(XMLScan.elementText(in: opfData, element: "dc:title"))
            ?? url.deletingPathExtension().lastPathComponent
        let author = nonBlank(XMLScan.elementText(in: opfData, element: "dc:creator"))
            ?? "Unknown Author"

        // A blank <dc:language/> means "no language", the same as no element: nil, never "".
        // (SpeechTuning.normalizedLanguage applies the same rule to books stored before this.)
        let language = nonBlank(XMLScan.elementText(in: opfData, element: "dc:language"))
        // 3. Manifest and spine, in file order.
        let package = XMLScan.package(in: opfData)

        // 4. Resolve spine → chapters. `linear="no"` items are auxiliary (notes, ads), not reading order.
        var chapters: [Chapter] = []
        for ref in package.spine where ref.linear {
            guard let item = package.item(id: ref.idref),
                  let itemData = EPUBPath.data(in: zip, href: item.href, relativeTo: opfDir) else { continue }
            let html = EPUBTextDecoding.decode(itemData)
            let plain = HTMLText.extract(from: html)
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let words = Tokenizer.tokenize(plain)
            // The number counts the chapters actually kept, so dropped spine items leave no gaps.
            let chapterTitle = HTMLText.firstHeading(from: html) ?? "Chapter \(chapters.count + 1)"
            chapters.append(Chapter(title: chapterTitle, plainText: plain, words: words, sourceID: ref.idref))
        }

        guard !chapters.isEmpty else { throw ParseError.noReadableContent }

        // 5. Cover image (best effort)
        let coverData = findCover(zip: zip, package: package, opfDir: opfDir)

        return EPUBDocument(title: title, author: author, chapters: chapters, coverImageData: coverData,
                            language: language)
    }

    private static func nonBlank(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// The first candidate that has bytes, best candidate first (and always in manifest order within a
    /// class, so the choice never depends on Dictionary ordering):
    ///   1. EPUB3 `properties="cover-image"`
    ///   2. the EPUB2 `<meta name="cover" content="id">` item, but only if it IS an image
    ///      (many files point it at the XHTML cover page; those bytes are not image data)
    ///   3. an image whose id or href mentions "cover"
    ///   4. the first image
    private static func findCover(zip: ZipArchive, package: OPFPackage, opfDir: String) -> Data? {
        var candidates: [ManifestItem] = package.manifest.filter { $0.properties.contains("cover-image") }
        if let id = package.metaCoverID, let item = package.item(id: id), isImage(item) { candidates.append(item) }
        let images = package.manifest.filter(isImage)
        candidates += images.filter { ($0.id + $0.href).lowercased().contains("cover") }
        candidates += images
        for item in candidates {
            if let data = EPUBPath.data(in: zip, href: item.href, relativeTo: opfDir), !data.isEmpty { return data }
        }
        return nil
    }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "svg", "bmp", "tif", "tiff", "heic"]

    private static func isImage(_ item: ManifestItem) -> Bool {
        if !item.mediaType.isEmpty { return item.mediaType.lowercased().hasPrefix("image/") }
        return imageExtensions.contains((item.href as NSString).pathExtension.lowercased())
    }
}

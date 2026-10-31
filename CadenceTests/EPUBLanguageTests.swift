import Testing
import Foundation
@testable import Cadence

/// `dc:language` parsing: a blank element means "no language" (nil), never "".
@MainActor
struct EPUBLanguageTests {

    /// A minimal EPUB as a STORED zip (method 0; `ZipArchive` does not check CRCs).
    private func epub(languageElement: String) -> Data {
        let container = """
        <?xml version="1.0"?><container><rootfiles><rootfile full-path="content.opf" \
        media-type="application/oebps-package+xml"/></rootfiles></container>
        """
        let opf = """
        <?xml version="1.0"?><package><metadata><dc:title>T</dc:title>\(languageElement)</metadata>\
        <manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/></manifest>\
        <spine><itemref idref="c1"/></spine></package>
        """
        let chapter = "<html><body><p>Hello there, friend.</p></body></html>"
        return Self.storedZip([("META-INF/container.xml", container), ("content.opf", opf), ("c1.xhtml", chapter)])
    }

    private static func storedZip(_ files: [(name: String, text: String)]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xffff) + u16((v >> 16) & 0xffff) }
        for f in files {
            let name = Data(f.name.utf8), body = Data(f.text.utf8)
            let offset = out.count
            out.append(contentsOf: u32(0x04034b50) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0) + u32(0)
                       + u32(body.count) + u32(body.count) + u16(name.count) + u16(0))
            out.append(name); out.append(body)
            central.append(contentsOf: u32(0x02014b50) + u16(20) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0) + u32(0)
                           + u32(body.count) + u32(body.count) + u16(name.count) + u16(0) + u16(0) + u16(0) + u16(0)
                           + u32(0) + u32(offset))
            central.append(name)
        }
        let cdOffset = out.count
        out.append(central)
        out.append(contentsOf: u32(0x06054b50) + u16(0) + u16(0) + u16(files.count) + u16(files.count)
                   + u32(central.count) + u32(cdOffset) + u16(0))
        return out
    }

    private func language(of languageElement: String) throws -> String? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lang-\(UUID().uuidString).epub")
        try epub(languageElement: languageElement).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try EPUBParser.parse(url: url).language
    }

    @Test func declaredLanguageIsKept() throws {
        #expect(try language(of: "<dc:language>fr-CA</dc:language>") == "fr-CA")
        #expect(try language(of: "<dc:language>  en-GB \n</dc:language>") == "en-GB")
    }

    /// Red if: a blank element is passed through as "" (or whitespace).
    @Test func blankLanguageElementIsNil() throws {
        #expect(try language(of: "<dc:language></dc:language>") == nil)
        #expect(try language(of: "<dc:language>   \n </dc:language>") == nil)
    }

    @Test func missingLanguageElementIsNil() throws {
        #expect(try language(of: "") == nil)
    }
}

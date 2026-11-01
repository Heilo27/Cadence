import Foundation

/// Builds tiny but valid EPUBs (STORED zip, method 0) for tests that need a real file on disk.
enum TestEPUBBuilder {
    static func epub(title: String, author: String = "Test Author", body: String = "Hello there, friend. This is a test.",
                     cover: Data? = nil) -> Data {
        let container = """
        <?xml version="1.0"?><container><rootfiles><rootfile full-path="content.opf" \
        media-type="application/oebps-package+xml"/></rootfiles></container>
        """
        let coverItem = cover == nil ? "" : "<item id=\"cover\" href=\"cover.png\" media-type=\"image/png\"/>"
        let opf = """
        <?xml version="1.0"?><package><metadata><dc:title>\(title)</dc:title><dc:creator>\(author)</dc:creator></metadata>\
        <manifest><item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>\(coverItem)</manifest>\
        <spine><itemref idref="c1"/></spine></package>
        """
        var files: [(name: String, data: Data)] = [
            ("META-INF/container.xml", Data(container.utf8)),
            ("content.opf", Data(opf.utf8)),
            ("c1.xhtml", Data("<html><body><p>\(body)</p><p>Second paragraph here, with more words.</p></body></html>".utf8)),
        ]
        if let cover { files.append(("cover.png", cover)) }
        return storedZip(files)
    }

    static func storedZip(_ files: [(name: String, data: Data)]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xffff) + u16((v >> 16) & 0xffff) }
        for f in files {
            let name = Data(f.name.utf8), body = f.data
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
}

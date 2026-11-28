import Foundation
import Compression
@testable import Cadence

/// Builds tiny EPUBs in memory (a STORED zip, method 0; `ZipArchive` does not check CRCs)
/// so extraction tests can exercise `EPUBParser.parse` end to end without binary fixtures.
enum EPUBFixture {
    static func zip(_ files: [(name: String, body: Data)]) -> Data {
        build(files.map { (name: $0.name, method: 0, payload: $0.body, declaredSize: $0.body.count) })
    }

    /// One DEFLATE entry (method 8). `declaredSize` is what the headers claim; it need not match the real size.
    static func deflatedZip(name: String, body: Data, declaredSize: Int? = nil) -> Data {
        build([(name: name, method: 8, payload: deflate(body), declaredSize: declaredSize ?? body.count)])
    }

    static func deflate(_ body: Data) -> Data {
        let capacity = body.count + 1024
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }
        let written = body.withUnsafeBytes { src -> Int in
            guard let base = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, capacity, base, body.count, nil, COMPRESSION_ZLIB)
        }
        return Data(bytes: dst, count: written)
    }

    private static func build(_ entries: [(name: String, method: Int, payload: Data, declaredSize: Int)]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xffff) + u16((v >> 16) & 0xffff) }
        for f in entries {
            let name = Data(f.name.utf8), body = f.payload
            let offset = out.count
            out.append(contentsOf: u32(0x04034b50) + u16(20) + u16(0) + u16(f.method) + u16(0) + u16(0) + u32(0)
                       + u32(body.count) + u32(f.declaredSize) + u16(name.count) + u16(0))
            out.append(name); out.append(body)
            central.append(contentsOf: u32(0x02014b50) + u16(20) + u16(20) + u16(0) + u16(f.method) + u16(0) + u16(0) + u32(0)
                           + u32(body.count) + u32(f.declaredSize) + u16(name.count) + u16(0) + u16(0) + u16(0) + u16(0)
                           + u32(0) + u32(offset))
            central.append(name)
        }
        let cdOffset = out.count
        out.append(central)
        out.append(contentsOf: u32(0x06054b50) + u16(0) + u16(0) + u16(entries.count) + u16(entries.count)
                   + u32(central.count) + u32(cdOffset) + u16(0))
        return out
    }

    /// An EPUB whose OPF lives at `opfPath`. `files` are full zip paths (not relative to the OPF).
    static func epub(opfPath: String = "content.opf", metadata: String = "<dc:title>T</dc:title>",
                     manifest: String, spine: String, files: [(name: String, body: Data)]) -> Data {
        let container = """
        <?xml version="1.0"?><container><rootfiles><rootfile full-path="\(opfPath)" \
        media-type="application/oebps-package+xml"/></rootfiles></container>
        """
        let opf = """
        <?xml version="1.0"?><package><metadata>\(metadata)</metadata>\
        <manifest>\(manifest)</manifest><spine>\(spine)</spine></package>
        """
        return zip([("META-INF/container.xml", Data(container.utf8)), (opfPath, Data(opf.utf8))] + files)
    }

    static func xhtml(_ body: String, head: String = "") -> Data {
        Data("<html><head>\(head)</head><body>\(body)</body></html>".utf8)
    }

    /// Writes `epub` to a temp file, parses it, and removes the file.
    static func parse(_ epub: Data, fileName: String = "book") throws -> EPUBDocument {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("epubfx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("\(fileName).epub")
        try epub.write(to: url)
        return try EPUBParser.parse(url: url)
    }
}

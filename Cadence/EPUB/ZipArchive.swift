import Foundation
import Compression

/// A minimal, dependency-free ZIP reader sufficient for EPUB files.
///
/// EPUBs are ZIP archives whose entries are either stored (method 0) or
/// deflated (method 8). We parse the End-of-Central-Directory record, walk the
/// central directory, and inflate entries on demand. This avoids pulling in a
/// third-party archiver for what is a well-specified, narrow format.
struct ZipArchive {
    struct Entry {
        let path: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    static let defaultMaxEntryBytes = 128 * 1024 * 1024

    private let data: Data
    private let maxEntryBytes: Int
    let entries: [Entry]
    private let entryByPath: [String: Entry]
    /// Lowercased path -> first entry in archive order, for `dataIgnoringCase(for:)`.
    private let entryByLowercasedPath: [String: Entry]

    init?(url: URL, maxEntryBytes: Int = ZipArchive.defaultMaxEntryBytes) {
        guard let data = try? Data(contentsOf: url) else { return nil }
        self.init(data: data, maxEntryBytes: maxEntryBytes)
    }

    init?(data: Data, maxEntryBytes: Int = ZipArchive.defaultMaxEntryBytes) {
        self.data = data
        self.maxEntryBytes = maxEntryBytes
        guard let eocd = ZipArchive.findEOCD(in: data) else { return nil }
        var parsed: [Entry] = []
        var offset = eocd.centralDirectoryOffset
        for _ in 0..<eocd.entryCount {
            guard offset + 46 <= data.count else { break }
            // Central directory file header signature 0x02014b50
            // Require the full 46-byte fixed header before reading any field.
            guard data.hasBytes(at: offset, width: 46),
                  data.readUInt32(at: offset) == 0x02014b50 else { break }
            let method = data.readUInt16(at: offset + 10)
            let compSize = Int(data.readUInt32(at: offset + 20))
            let uncompSize = Int(data.readUInt32(at: offset + 24))
            let nameLen = Int(data.readUInt16(at: offset + 28))
            let extraLen = Int(data.readUInt16(at: offset + 30))
            let commentLen = Int(data.readUInt16(at: offset + 32))
            let localOffset = Int(data.readUInt32(at: offset + 42))
            let nameStart = offset + 46
            guard nameLen >= 0, extraLen >= 0, commentLen >= 0,
                  data.hasBytes(at: nameStart, width: nameLen) else { break }
            let nameData = data.subdata(in: nameStart..<(nameStart + nameLen))
            let path = String(data: nameData, encoding: .utf8) ?? ""
            parsed.append(Entry(
                path: path,
                compressionMethod: method,
                compressedSize: compSize,
                uncompressedSize: uncompSize,
                localHeaderOffset: localOffset
            ))
            offset = nameStart + nameLen + extraLen + commentLen
        }
        self.entries = parsed
        self.entryByPath = Dictionary(parsed.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        self.entryByLowercasedPath = Dictionary(parsed.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
    }

    func data(for path: String) -> Data? {
        guard let entry = entryByPath[path] else { return nil }
        return extract(entry)
    }

    /// Like `data(for:)` but ignoring letter case; if several entries differ only by case, the first in
    /// archive order wins. A fallback only: callers try the exact name first.
    func dataIgnoringCase(for path: String) -> Data? {
        guard let entry = entryByLowercasedPath[path.lowercased()] else { return nil }
        return extract(entry)
    }

    func firstEntry(withSuffix suffix: String) -> Entry? {
        entries.first { $0.path.lowercased().hasSuffix(suffix.lowercased()) }
    }

    private func extract(_ entry: Entry) -> Data? {
        // Local file header is 30 bytes + name + extra, then the data.
        let base = entry.localHeaderOffset
        guard base >= 0, data.hasBytes(at: base, width: 30),
              data.readUInt32(at: base) == 0x04034b50 else { return nil }
        let nameLen = Int(data.readUInt16(at: base + 26))
        let extraLen = Int(data.readUInt16(at: base + 28))
        let dataStart = base + 30 + nameLen + extraLen
        guard entry.compressedSize >= 0,
              data.hasBytes(at: dataStart, width: entry.compressedSize) else { return nil }
        let raw = data.subdata(in: dataStart..<(dataStart + entry.compressedSize))

        switch entry.compressionMethod {
        case 0: // stored
            return raw
        case 8: // deflate
            guard entry.uncompressedSize <= maxEntryBytes else { return nil }
            return ZipArchive.inflate(raw, maxBytes: maxEntryBytes)
        default:
            return nil
        }
    }

    private static func inflate(_ input: Data, maxBytes: Int) -> Data? {
        guard !input.isEmpty else { return Data() }
        let chunkSize = 64 * 1024
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { scratch.deallocate() }
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }
        guard compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(streamPtr) }

        return input.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Data? in
            guard let srcBase = src.bindMemory(to: UInt8.self).baseAddress else { return nil }
            streamPtr.pointee.src_ptr = srcBase
            streamPtr.pointee.src_size = input.count
            streamPtr.pointee.dst_ptr = scratch
            streamPtr.pointee.dst_size = chunkSize

            var output = Data()
            while true {
                let status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - streamPtr.pointee.dst_size
                if produced > 0 {
                    guard output.count + produced <= maxBytes else { return nil }
                    output.append(scratch, count: produced)
                    streamPtr.pointee.dst_ptr = scratch
                    streamPtr.pointee.dst_size = chunkSize
                }
                switch status {
                case COMPRESSION_STATUS_END:
                    return output.isEmpty ? nil : output
                case COMPRESSION_STATUS_OK:
                    if produced == 0 { return nil }
                    continue
                default:
                    return nil
                }
            }
        }
    }

    // MARK: EOCD

    private struct EOCD {
        let entryCount: Int
        let centralDirectoryOffset: Int
    }

    private static func findEOCD(in data: Data) -> EOCD? {
        // EOCD signature 0x06054b50, scan from the end (comment may follow).
        let sig: [UInt8] = [0x50, 0x4b, 0x05, 0x06]
        let minSize = 22
        guard data.count >= minSize else { return nil }
        var i = data.count - minSize
        let lowerBound = max(0, data.count - minSize - 65_536)
        while i >= lowerBound {
            if data.byte(at: i) == sig[0], data.byte(at: i+1) == sig[1],
               data.byte(at: i+2) == sig[2], data.byte(at: i+3) == sig[3] {
                let count = Int(data.readUInt16(at: i + 10))
                let cdOffset = Int(data.readUInt32(at: i + 16))
                // Reject a central-directory offset that points outside the file.
                guard cdOffset >= 0, cdOffset <= data.count else { i -= 1; continue }
                return EOCD(entryCount: count, centralDirectoryOffset: cdOffset)
            }
            i -= 1
        }
        return nil
    }
}

private extension Data {
    /// Bounds- and slice-safe byte access. `Data` slices are NOT zero-based, so
    /// index relative to `startIndex`; return 0 when the offset is out of range
    /// rather than trapping — a malformed/truncated EPUB must never crash.
    func byte(at offset: Int) -> UInt8 {
        guard offset >= 0, offset < count else { return 0 }
        return self[index(startIndex, offsetBy: offset)]
    }
    /// True only if all `width` bytes starting at `offset` are in range.
    func hasBytes(at offset: Int, width: Int) -> Bool {
        offset >= 0 && width >= 0 && offset + width <= count
    }
    func readUInt16(at offset: Int) -> UInt16 {
        UInt16(byte(at: offset)) | (UInt16(byte(at: offset + 1)) << 8)
    }
    func readUInt32(at offset: Int) -> UInt32 {
        UInt32(byte(at: offset)) | (UInt32(byte(at: offset + 1)) << 8)
        | (UInt32(byte(at: offset + 2)) << 16) | (UInt32(byte(at: offset + 3)) << 24)
    }
}

import Foundation

/// Turns the raw bytes of a spine document into a String, honouring what the file says about itself.
///
/// Order: a byte-order mark (UTF-8 / UTF-16), BOM-less UTF-16 (NUL bytes interleaved with ASCII),
/// the `encoding` of the XML declaration or the `charset` of a `<meta>` in the first kilobyte, then
/// UTF-8, then Windows-1252 and Latin-1 for legacy files that declare nothing.
enum EPUBTextDecoding {
    static func decode(_ data: Data) -> String {
        let b = [UInt8](data.prefix(4))
        if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if b.count >= 2, b[0] == 0xFF, b[1] == 0xFE { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? "" }
        if b.count >= 2, b[0] == 0xFE, b[1] == 0xFF { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? "" }
        if b.count >= 4, b[0] != 0, b[1] == 0, b[2] != 0, b[3] == 0 { return String(data: data, encoding: .utf16LittleEndian) ?? "" }
        if b.count >= 4, b[0] == 0, b[1] != 0, b[2] == 0, b[3] != 0 { return String(data: data, encoding: .utf16BigEndian) ?? "" }

        if let declared = declaredEncoding(in: data), let text = String(data: data, encoding: declared) {
            return text
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// The encoding named by `<?xml ... encoding="x"?>` or a `charset=x` in the first kilobyte, if it is
    /// one Foundation knows and a single-byte-compatible one (UTF-16/32 declarations on bytes that
    /// are not UTF-16 are wrong, so they are ignored).
    private static let declaration = try? NSRegularExpression(
        pattern: #"(?:encoding|charset)\s*=\s*["']?([A-Za-z0-9_.:\-]+)"#, options: [.caseInsensitive])

    static func declaredEncoding(in data: Data) -> String.Encoding? {
        let head = String(decoding: data.prefix(1024), as: UTF8.self)
        guard let re = declaration,
              let m = re.firstMatch(in: head, range: NSRange(head.startIndex..., in: head)),
              let r = Range(m.range(at: 1), in: head) else { return nil }
        let cf = CFStringConvertIANACharSetNameToEncoding(String(head[r]) as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        switch encoding {
        case .utf16, .utf16LittleEndian, .utf16BigEndian, .utf32, .utf32LittleEndian, .utf32BigEndian: return nil
        default: return encoding
        }
    }
}

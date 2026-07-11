import Testing
import Foundation
@testable import Cadence

/// The content-hash used for import dedupe: identical bytes → identical hash,
/// different bytes → different hash. This is what stops the same book being
/// added twice.
struct ImportDedupeTests {

    private func tempFile(_ contents: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".epub")
        try contents.write(to: url)
        return url
    }

    @Test func identicalFilesHashEqual() throws {
        let data = Data("the same book bytes".utf8)
        let a = try tempFile(data)
        let b = try tempFile(data)
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let ha = try EPUBHash.sha256(of: a)
        let hb = try EPUBHash.sha256(of: b)
        #expect(ha == hb)
        #expect(ha.count == 64)   // SHA256 hex
    }

    @Test func differentFilesHashDiffer() throws {
        let a = try tempFile(Data("book one".utf8))
        let b = try tempFile(Data("book two".utf8))
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        #expect(try EPUBHash.sha256(of: a) != EPUBHash.sha256(of: b))
    }

    @Test func hashesLargeFileWithoutError() throws {
        // >1MB to exercise the streaming chunk loop.
        let big = Data(repeating: 0xAB, count: 3 * (1 << 20) + 17)
        let url = try tempFile(big)
        defer { try? FileManager.default.removeItem(at: url) }
        let h = try EPUBHash.sha256(of: url)
        #expect(h.count == 64)
    }
}

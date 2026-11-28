import Testing
import Foundation
@testable import Cadence

/// Regression tests for the L1 diagnostic P0: malformed/truncated EPUB archives
/// must never crash the parser (they should fail gracefully to nil/empty).
struct ZipSafetyTests {

    @Test func emptyDataDoesNotCrash() {
        #expect(ZipArchive(data: Data()) == nil)
    }

    @Test func randomBytesDoNotCrash() {
        // 200 bytes of junk — no valid EOCD; must return nil, not trap.
        var bytes = Data()
        for i in 0..<200 { bytes.append(UInt8(i % 256)) }
        #expect(ZipArchive(data: bytes) == nil)
    }

    @Test func truncatedEOCDSignatureDoesNotCrash() {
        // EOCD signature near the very end with no room for its 22-byte record —
        // the old code read past the buffer here.
        var bytes = Data(repeating: 0, count: 10)
        bytes.append(contentsOf: [0x50, 0x4b, 0x05, 0x06])  // sig at the tail
        // No trailing fields. Must not crash.
        let archive = ZipArchive(data: bytes)
        // Either nil or a zero-entry archive is fine — the point is no trap.
        #expect(archive == nil || archive?.entries.isEmpty == true)
    }

    @Test func garbageCentralDirectoryOffsetDoesNotCrash() {
        // Valid-looking EOCD whose central-directory offset points way past EOF.
        var full = Data(repeating: 0, count: 40)
        full.append(contentsOf: [0x50, 0x4b, 0x05, 0x06]) // sig
        full.append(contentsOf: [0,0, 0,0, 1,0, 1,0])     // disk nums + entry counts=1
        full.append(contentsOf: [0,0,0,0])                 // cd size
        full.append(contentsOf: [0xFF,0xFF,0xFF,0x7F])     // cd offset = huge
        full.append(contentsOf: [0,0])                     // comment len
        // Must not crash; a bad offset is rejected.
        _ = ZipArchive(data: full)
        #expect(Bool(true))   // reaching here without a trap is the assertion
    }

    private static func patterned(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 * 7) % 251) })
    }

    @Test func aDeflatedEntryThatInflatesPastTheCapIsRefused() throws {
        let bomb = Data(repeating: 0, count: 4 * 1024 * 1024)
        let zip = EPUBFixture.deflatedZip(name: "bomb.xhtml", body: bomb, declaredSize: 100)
        let archive = try #require(ZipArchive(data: zip, maxEntryBytes: 256 * 1024))
        #expect(archive.data(for: "bomb.xhtml") == nil)
    }

    @Test func aDeclaredSizeAboveTheCapIsRefusedWhateverTheEntryHolds() throws {
        let zip = EPUBFixture.deflatedZip(name: "huge.xhtml", body: Self.patterned(1_000), declaredSize: 512 * 1024 * 1024)
        let archive = try #require(ZipArchive(data: zip, maxEntryBytes: 1024 * 1024))
        #expect(archive.data(for: "huge.xhtml") == nil)
    }

    @Test func aDeflatedEntryWithinTheCapInflatesInFull() throws {
        let body = Self.patterned(300_000)
        let archive = try #require(ZipArchive(data: EPUBFixture.deflatedZip(name: "ok.xhtml", body: body), maxEntryBytes: 1024 * 1024))
        #expect(archive.data(for: "ok.xhtml") == body)
    }

    @Test func aHeaderThatUnderstatesTheSizeDoesNotTruncateTheEntry() throws {
        let body = Self.patterned(300_000)
        let zip = EPUBFixture.deflatedZip(name: "lie.xhtml", body: body, declaredSize: 10)
        let archive = try #require(ZipArchive(data: zip, maxEntryBytes: 1024 * 1024))
        #expect(archive.data(for: "lie.xhtml") == body)
    }
}

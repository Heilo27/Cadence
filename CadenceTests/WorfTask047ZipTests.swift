import Testing
import Foundation
@testable import Cadence

private enum WorfZip {
    struct Item {
        let name: String
        let method: Int
        let payload: Data
        let declared: Int
    }

    static func stored(_ name: String, _ body: Data) -> Item {
        Item(name: name, method: 0, payload: body, declared: body.count)
    }

    static func deflated(_ name: String, _ body: Data, declared: Int? = nil) -> Item {
        Item(name: name, method: 8, payload: EPUBFixture.deflate(body), declared: declared ?? body.count)
    }

    static func raw(_ name: String, payload: Data, declared: Int) -> Item {
        Item(name: name, method: 8, payload: payload, declared: declared)
    }

    static func archive(_ items: [Item]) -> Data {
        var out = Data(), central = Data()
        func u16(_ v: Int) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)] }
        func u32(_ v: Int) -> [UInt8] { u16(v & 0xffff) + u16((v >> 16) & 0xffff) }
        for f in items {
            let name = Data(f.name.utf8)
            let offset = out.count
            out.append(contentsOf: u32(0x04034b50) + u16(20) + u16(0) + u16(f.method) + u16(0) + u16(0) + u32(0)
                       + u32(f.payload.count) + u32(f.declared) + u16(name.count) + u16(0))
            out.append(name); out.append(f.payload)
            central.append(contentsOf: u32(0x02014b50) + u16(20) + u16(20) + u16(0) + u16(f.method) + u16(0) + u16(0) + u32(0)
                           + u32(f.payload.count) + u32(f.declared) + u16(name.count) + u16(0) + u16(0) + u16(0) + u16(0)
                           + u32(0) + u32(offset))
            central.append(name)
        }
        let cdOffset = out.count
        out.append(central)
        out.append(contentsOf: u32(0x06054b50) + u16(0) + u16(0) + u16(items.count) + u16(items.count)
                   + u32(central.count) + u32(cdOffset) + u16(0))
        return out
    }

    static func pattern(_ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 7)) })
    }

    static func read(_ item: Item, cap: Int) -> Data? {
        ZipArchive(data: archive([item]), maxEntryBytes: cap)?.data(for: item.name)
    }
}

struct WorfTask047ZipTests {

    @Test func entryExactlyAtTheCapIsReadInFull() {
        let body = WorfZip.pattern(1000)
        let got = WorfZip.read(WorfZip.deflated("a.xhtml", body), cap: 1000)
        #expect(got?.count == 1000)
        #expect(got == body)
    }

    @Test func entryOneByteOverTheCapIsMissing() {
        let body = WorfZip.pattern(1001)
        #expect(WorfZip.read(WorfZip.deflated("a.xhtml", body), cap: 1000) == nil)
    }

    @Test func entryOneByteUnderTheCapIsReadInFull() {
        let body = WorfZip.pattern(999)
        #expect(WorfZip.read(WorfZip.deflated("a.xhtml", body), cap: 1000) == body)
    }

    @Test func headerLyingSmallCannotSmuggleAnOverCapEntryPast() {
        let body = Data(repeating: 0x41, count: 5000)
        let item = WorfZip.deflated("bomb.xhtml", body, declared: 10)
        #expect(WorfZip.read(item, cap: 1000) == nil)
    }

    @Test func headerDeclaringOverTheCapIsMissingEvenWhenTheRealSizeFits() {
        let body = WorfZip.pattern(100)
        let item = WorfZip.deflated("a.xhtml", body, declared: 1001)
        #expect(WorfZip.read(item, cap: 1000) == nil)
    }

    @Test func headerDeclaringExactlyTheCapWithSmallRealBodyIsReadInFull() {
        let body = WorfZip.pattern(100)
        let item = WorfZip.deflated("a.xhtml", body, declared: 1000)
        #expect(WorfZip.read(item, cap: 1000) == body)
    }

    @Test func headerDeclaringFarLessThanTheRealSizeIsNeverCutShort() {
        let body = WorfZip.pattern(900)
        let item = WorfZip.deflated("a.xhtml", body, declared: 10)
        #expect(WorfZip.read(item, cap: 1000) == body)
    }

    @Test func headerDeclaringFarMoreThanTheRealSizeWithinCapReturnsTheRealBytes() {
        let body = WorfZip.pattern(10)
        let item = WorfZip.deflated("a.xhtml", body, declared: 990)
        #expect(WorfZip.read(item, cap: 1000) == body)
    }

    @Test func maximumDeclaredSizeIsMissingWithoutInflating() {
        let body = WorfZip.pattern(50)
        let item = WorfZip.deflated("a.xhtml", body, declared: Int(UInt32.max))
        #expect(WorfZip.read(item, cap: ZipArchive.defaultMaxEntryBytes) == nil)
    }

    @Test(arguments: [65_535, 65_536, 65_537, 131_072, 200_001])
    func capIsExactAcrossTheDecoderChunkBoundary(size: Int) {
        let body = WorfZip.pattern(size)
        let item = WorfZip.deflated("a.xhtml", body, declared: 1)
        #expect(WorfZip.read(item, cap: size) == body, "size \(size) at cap")
        #expect(WorfZip.read(item, cap: size - 1) == nil, "size \(size) one over cap")
    }

    @Test func largeBombOfZerosIsRejectedAgainstASmallCap() {
        let body = Data(repeating: 0, count: 20 * 1024 * 1024)
        let item = WorfZip.deflated("bomb.xhtml", body, declared: 100)
        #expect(item.payload.count < 100_000)
        #expect(WorfZip.read(item, cap: 1024 * 1024) == nil)
    }

    @Test func overCapEntryDoesNotMakeItsNeighboursUnreadable() {
        let small = WorfZip.pattern(300)
        let big = Data(repeating: 7, count: 5000)
        let stored = WorfZip.pattern(77)
        let data = WorfZip.archive([
            WorfZip.deflated("small.xhtml", small),
            WorfZip.deflated("big.xhtml", big, declared: 3),
            WorfZip.stored("plain.txt", stored),
        ])
        let zip = ZipArchive(data: data, maxEntryBytes: 1000)
        #expect(zip?.entries.count == 3)
        #expect(zip?.data(for: "big.xhtml") == nil)
        #expect(zip?.data(for: "small.xhtml") == small)
        #expect(zip?.data(for: "plain.txt") == stored)
        #expect(zip?.dataIgnoringCase(for: "BIG.XHTML") == nil)
        #expect(zip?.dataIgnoringCase(for: "SMALL.xhtml") == small)
    }

    @Test func urlInitialiserHonoursTheCapItIsGiven() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("worf047-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let body = Data(repeating: 9, count: 5000)
        let url = dir.appendingPathComponent("b.zip")
        try WorfZip.archive([WorfZip.deflated("a.xhtml", body, declared: 5)]).write(to: url)
        #expect(ZipArchive(url: url, maxEntryBytes: 1000)?.data(for: "a.xhtml") == nil)
        #expect(ZipArchive(url: url, maxEntryBytes: 5000)?.data(for: "a.xhtml") == body)
    }

    @Test func truncatedDeflateStreamYieldsNothingNotPartialBytes() {
        let body = WorfZip.pattern(40_000)
        let full = EPUBFixture.deflate(body)
        let half = full.prefix(full.count / 2)
        let item = WorfZip.raw("a.xhtml", payload: Data(half), declared: 40_000)
        #expect(WorfZip.read(item, cap: 1 << 20) == nil)
    }

    @Test func garbagePayloadYieldsNothing() {
        let junk = Data((0..<500).map { UInt8(truncatingIfNeeded: $0 &* 197 &+ 13) })
        let item = WorfZip.raw("a.xhtml", payload: junk, declared: 500)
        #expect(WorfZip.read(item, cap: 1 << 20) == nil)
    }

    @Test func storedEntryIsReturnedVerbatim() {
        let body = WorfZip.pattern(2000)
        #expect(WorfZip.read(WorfZip.stored("a.bin", body), cap: 1000) == body)
    }
}

@Suite(.serialized)
struct WorfTask047ZipDefaultCapTests {

    @Test func defaultCapIs128MiB() {
        #expect(ZipArchive.defaultMaxEntryBytes == 134_217_728)
    }

    @Test func entryExactlyAt128MiBIsReadInFullByDefault() {
        let size = 128 * 1024 * 1024
        var body = Data(count: size)
        body[0] = 1
        body[size / 2] = 2
        body[size - 1] = 3
        let item = WorfZip.deflated("huge.xhtml", body, declared: 1)
        guard let zip = ZipArchive(data: WorfZip.archive([item])) else { Issue.record("archive failed to open"); return }
        guard let got = zip.data(for: "huge.xhtml") else { Issue.record("exact-cap entry came back missing"); return }
        #expect(got.count == size)
        #expect(got[0] == 1 && got[size / 2] == 2 && got[size - 1] == 3)
    }

    @Test func entryOneByteOver128MiBIsMissingByDefaultEvenWithALyingHeader() {
        let size = 128 * 1024 * 1024 + 1
        let body = Data(count: size)
        let item = WorfZip.deflated("huge.xhtml", body, declared: 1)
        #expect(ZipArchive(data: WorfZip.archive([item]))?.data(for: "huge.xhtml") == nil)
    }

    @Test func entryDeclaringOver128MiBIsMissingByDefault() {
        let item = WorfZip.deflated("huge.xhtml", Data(count: 1000), declared: 128 * 1024 * 1024 + 1)
        #expect(ZipArchive(data: WorfZip.archive([item]))?.data(for: "huge.xhtml") == nil)
    }
}

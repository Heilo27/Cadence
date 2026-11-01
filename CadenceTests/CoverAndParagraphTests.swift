import Testing
import UIKit
import Foundation
@testable import Cadence

/// P5 (cover decode off-main + cache), P6 (paragraph split once per chapter), P8 (stable cover colour).
@MainActor
struct CoverAndParagraphTests {

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0, mainThread = false
        func hit() { lock.lock(); n += 1; if Thread.isMainThread { mainThread = true }; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        var sawMainThread: Bool { lock.lock(); defer { lock.unlock() }; return mainThread }
    }

    private func writeImage(width: Int, height: Int) throws -> URL {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height),
                                               format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }())
        let img = renderer.image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).png")
        try #require(img.pngData()).write(to: url)
        return url
    }

    @Test func downsampleShrinksTheLongEdge() throws {
        let url = try writeImage(width: 1800, height: 2700)
        defer { try? FileManager.default.removeItem(at: url) }
        let img = try #require(CoverImageLoader.downsample(url, maxPixel: 600))
        let longEdge = max(img.size.width * img.scale, img.size.height * img.scale)
        #expect(longEdge <= 600)
        #expect(longEdge >= 590)
    }

    @Test func corruptOrMissingCoverIsNilNotACrash() async throws {
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(UUID().uuidString).img")
        try Data("not an image".utf8).write(to: bad)
        defer { try? FileManager.default.removeItem(at: bad) }
        let loader = CoverImageLoader()
        #expect(await loader.load(url: bad) == nil)
        #expect(await loader.load(url: bad.appendingPathExtension("missing")) == nil)
    }

    @Test func decodeRunsOffTheMainThreadOnceAndIsThenCached() async throws {
        let url = try writeImage(width: 40, height: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let counter = Counter()
        let loader = CoverImageLoader(decode: { u, size in counter.hit(); return CoverImageLoader.downsample(u, maxPixel: size) })

        #expect(loader.cached(for: url) == nil)
        let first = try #require(await loader.load(url: url))
        let second = try #require(await loader.load(url: url))

        #expect(counter.count == 1, "second load must come from the cache")
        #expect(!counter.sawMainThread, "decoding must not run on the main thread")
        #expect(first === second)
        #expect(loader.cached(for: url) === first)

        loader.evict(url)
        #expect(loader.cached(for: url) == nil)
        _ = await loader.load(url: url)
        #expect(counter.count == 2)
    }

    @Test func paragraphsAreSplitOncePerChapter() throws {
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("para-\(UUID().uuidString).epub")
        try TestEPUBBuilder.epub(title: "P", body: "One two three.").write(to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let chapter = try #require(EPUBParser.parse(url: src).chapters.first)

        let cache = ParagraphCache()
        var last: [HighlightedTextView.Paragraph] = []
        for _ in 0..<50 { last = cache.paragraphs(for: chapter) }   // one call per spoken word
        #expect(cache.splitCount == 1)
        #expect(last.count == 2)
        #expect(last.map(\.text) == HighlightedTextView.paragraphs(for: chapter).map(\.text))

        let other = try #require(EPUBParser.parse(url: src).chapters.first)   // a different chapter value
        _ = cache.paragraphs(for: other)
        #expect(cache.splitCount == 2)
    }

    @Test func generatedCoverColourIsStableAcrossLaunches() {
        // Literals computed independently (python, FNV-1a 64 over UTF-8, mod 360, / 360).
        #expect(GeneratedCover.hue(for: "Moby-Dick") == 50.0 / 360.0)
        #expect(GeneratedCover.hue(for: "Pride and Prejudice") == 311.0 / 360.0)
        #expect(GeneratedCover.hue(for: "Caf\u{00E9} \u{00DC}n\u{00EF}code") == 173.0 / 360.0)
        for t in ["", "x", String(repeating: "long ", count: 500)] {
            let h = GeneratedCover.hue(for: t)
            #expect(h >= 0 && h < 1)
        }
    }
}

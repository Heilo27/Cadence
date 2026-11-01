import Testing
import Foundation
@testable import Cadence

/// TASK-010: the v2 -> v3 extraction step. A book already moved once (by the TASK-007 build, v2
/// coordinates) can shift again under the v3 extractor, so it is migrated once more from
/// `LegacyExtractionV2`.
///
/// IMPLEMENTER-AUTHORED (O'Brien): these check my reading of the spec; Worf is to attack them.

private typealias Pos = PositionMigration.Position

struct ExtractionVersionMarkerTests {
    private func marker() -> PositionMigration.Marker {
        PositionMigration.Marker(defaults: UserDefaults(suiteName: "ev-\(UUID().uuidString)")!)
    }
    private let v2Stamp = Date(timeIntervalSince1970: 1_000_000)
    private let v3Stamp = Date(timeIntervalSince1970: 2_000_000)

    /// A defaults suite as the TASK-007 build left it: v2 stamp, some books migrated to v2.
    private func upgradedMarker(v2Migrated: [UUID] = []) -> PositionMigration.Marker {
        let defaults = UserDefaults(suiteName: "ev-\(UUID().uuidString)")!
        defaults.set(v2Stamp.timeIntervalSince1970, forKey: "epub.extraction.v2.since")
        defaults.set(v2Migrated.map(\.uuidString), forKey: "epub.extraction.v2.migrated")
        return PositionMigration.Marker(defaults: defaults)
    }

    @Test func aBookFromBeforeAnyStampIsV1() {
        #expect(marker().migrationSource(bookID: UUID(), addedAt: .now) == .v1)
    }

    @Test func afterTheUpgradeAV1BookStaysV1AndAV2BookIsV2() {
        let moved = UUID()
        let m = upgradedMarker(v2Migrated: [moved])
        m.stampIfNeeded(now: v3Stamp)   // the v3 build's first parse
        let beforeV2 = v2Stamp.addingTimeInterval(-60)
        let betweenStamps = v2Stamp.addingTimeInterval(60)
        #expect(m.migrationSource(bookID: UUID(), addedAt: beforeV2) == .v1)       // never opened by the v2 build
        #expect(m.migrationSource(bookID: moved, addedAt: beforeV2) == .v2)        // moved to v2 coordinates
        #expect(m.migrationSource(bookID: UUID(), addedAt: betweenStamps) == .v2)  // imported by the v2 build
        #expect(m.migrationSource(bookID: UUID(), addedAt: v3Stamp.addingTimeInterval(60)) == nil) // v3 import
    }

    @Test func aMigratedBookIsCurrentAndStaysSo() {
        let m = upgradedMarker()
        m.stampIfNeeded(now: v3Stamp)
        let id = UUID()
        let old = v2Stamp.addingTimeInterval(60)
        #expect(m.migrationSource(bookID: id, addedAt: old) == .v2)
        m.markMigrated(bookID: id)
        #expect(m.migrationSource(bookID: id, addedAt: old) == nil)
        #expect(!m.needsMigration(bookID: id, addedAt: old))
    }

    @Test func aFreshInstallStampsBothAndNothingNeedsMigration() {
        let m = marker()
        m.stampIfNeeded(now: v3Stamp)
        #expect(m.migrationSource(bookID: UUID(), addedAt: v3Stamp.addingTimeInterval(1)) == nil)
        #expect(m.migrationSource(bookID: UUID(), addedAt: v3Stamp.addingTimeInterval(-1)) == .v1)
    }

    @Test func stampsAreWrittenOnce() {
        let m = upgradedMarker()
        m.stampIfNeeded(now: v3Stamp)
        m.stampIfNeeded(now: v3Stamp.addingTimeInterval(9_000_000))
        #expect(m.migrationSource(bookID: UUID(), addedAt: v3Stamp.addingTimeInterval(1)) == nil)
        #expect(m.migrationSource(bookID: UUID(), addedAt: v2Stamp.addingTimeInterval(1)) == .v2)
    }
}

/// End to end on a real archive: the v2 and v3 extractors disagree, a place saved in v2 coordinates
/// still lands on the same word, and the frozen v2 copy keeps the old behavior.
struct ExtractionVersionStepEndToEndTests {
    private func write(_ epub: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("evs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("book.epub")
        try epub.write(to: url)
        return url
    }

    /// Chapter 1 has a script with a comment marker (v2 deleted the text up to the next `-->`), chapter
    /// 2 is referenced with a case-mismatched href (v2 dropped it).
    private func book() -> Data {
        let prose = (0..<40).map { "word\($0)" }.joined(separator: " ")
        return EPUBFixture.epub(
            manifest: """
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>\
            <item id="c2" href="Text/Two.xhtml" media-type="application/xhtml+xml"/>\
            <item id="c3" href="c3.xhtml?v=2" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/>"#,
            files: [
                ("c1.xhtml", EPUBFixture.xhtml(
                    "<script>var s = \"<!--\";</script><p>before \(prose)</p><!-- end -->")),
                ("text/two.xhtml", EPUBFixture.xhtml("<h4>Two</h4><p>second chapter words live here</p>")),
                ("c3.xhtml", EPUBFixture.xhtml("<p>third <a title=\"a>b\">chapter</a> words</p>"))
            ])
    }

    @Test func v2AndV3DisagreeAndAV2PlaceFollowsTheWord() throws {
        let url = try write(book())
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let v2 = LegacyExtractionV2.chapters(url: url)
        let v3 = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)

        #expect(v2.count < v3.count)   // v2 dropped the case-mismatched and the ?query chapters
        #expect(v3.count == 3)
        // v2 lost chapter 1's body to the script's comment marker; v3 has it.
        #expect(v2[0].words.count < v3[0].words.count)

        // A v2 place in the v2 chapter that became chapter index 1 in v3 is not constructible (v2 had no
        // such chapter); the surviving chapter-1 place is still the same chapter.
        let moved = PositionMigration.map(Pos(chapter: 0, word: 0), legacy: v2, new: v3)
        #expect(moved.chapter == 0)

        // Routing: the dispatcher returns v2's text for .v2 and the live-frozen v1 for .v1.
        #expect(PositionMigration.legacyChapters(url: url, version: .v2).map(\.words) == v2.map(\.words))
        #expect(PositionMigration.legacyChapters(url: url, version: .v1).map(\.words) == LegacyExtraction.chapters(url: url).map(\.words))
    }

    /// A place in the MIDDLE of a v2 book, not just (0,0). v2 dropped chapter "Two" (case-mismatched href),
    /// so the v2 chapter indexes are one lower than v3's from there on, and v2 leaked the tail of a
    /// quoted `>` attribute into chapter 1's text, so its word indexes are one higher. Every v2 word of
    /// every v2 chapter must land on the same word in v3.
    @Test func aMidBookV2PlaceLandsOnTheSameWordInV3() throws {
        func prose(_ tag: String) -> String { (0..<30).map { "\(tag)\($0)" }.joined(separator: " ") }
        let epub = EPUBFixture.epub(
            manifest: """
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>\
            <item id="c2" href="Text/Two.xhtml" media-type="application/xhtml+xml"/>\
            <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
            """,
            spine: #"<itemref idref="c1"/><itemref idref="c2"/><itemref idref="c3"/>"#,
            files: [
                ("c1.xhtml", EPUBFixture.xhtml("<p>alpha <a title=\"a>b\"> link</a> \(prose("one"))</p>")),
                ("text/two.xhtml", EPUBFixture.xhtml("<p>\(prose("two"))</p>")),
                ("c3.xhtml", EPUBFixture.xhtml("<p>\(prose("three"))</p>"))
            ])
        let url = try write(epub)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let v2 = LegacyExtractionV2.chapters(url: url)
        let v3 = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)
        #expect(v2.count == 2)
        #expect(v3.count == 3)
        #expect(v2[0].words.count == v3[0].words.count + 1)   // the leaked attribute tail

        let mapper = PositionMigration.Mapper(legacy: v2, new: v3)
        // Third-book chapter, word 17: v2 index (1, 17) must become v3 index (2, 17).
        let mid = mapper.map(Pos(chapter: 1, word: 17))
        #expect(mid == Pos(chapter: 2, word: 17))
        #expect(v3[mid.chapter].words[mid.word] == "three17")
        // Every word of every v2 chapter, including the shifted ones in chapter 1.
        for (c, chapter) in v2.enumerated() {
            for w in chapter.words.indices where PositionMigration.normalize(chapter.words[w]).hasPrefix("one")
                || PositionMigration.normalize(chapter.words[w]).hasPrefix("three") {
                let moved = mapper.map(Pos(chapter: c, word: w))
                #expect(v3.indices.contains(moved.chapter) && v3[moved.chapter].words.indices.contains(moved.word))
                guard v3.indices.contains(moved.chapter), v3[moved.chapter].words.indices.contains(moved.word) else { continue }
                #expect(PositionMigration.normalize(v3[moved.chapter].words[moved.word]) == PositionMigration.normalize(chapter.words[w]),
                        "v2 (\(c), \(w)) \(chapter.words[w]) moved to (\(moved.chapter), \(moved.word))")
            }
        }
    }

    /// Where v2 and v3 produce the same text, v3 must not change a word (the step is not a rewrite).
    @Test func constructFreeTextIsIdenticalInV2AndV3() throws {
        let epub = EPUBFixture.epub(
            manifest: #"<item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>"#,
            spine: #"<itemref idref="a"/>"#,
            files: [("a.xhtml", EPUBFixture.xhtml(
                "<h1>Title</h1><p class=\"x\">Plain <em>text</em> &amp; more &mdash; here.</p><hr/><p>After the break.</p>"))])
        let url = try write(epub)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let v2 = LegacyExtractionV2.chapters(url: url)
        let v3 = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)
        #expect(v2.map(\.words) == v3.map(\.words))
    }

    /// The seven real books, read-only: places sampled in the v2 text land on the same word of the v3 text.
    @Test func realBooksKeepTheirPlaceFromV2() throws {
        let home = ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSHomeDirectory()
        let dir = URL(fileURLWithPath: home)
            .appendingPathComponent("Documents/Development/Playwrite/the-second-time/final/epub")
        let books = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "epub" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        // Missing books must fail loudly: a silent return here once let this check pass on a machine
        // that could not see them.
        guard !books.isEmpty else {
            Issue.record("the seven real books are missing from \(dir.path): this check cannot run")
            return
        }
        #expect(books.count == 7, "expected the seven real books, found \(books.count)")

        var report: [String] = []
        for url in books {
            let v2 = LegacyExtractionV2.chapters(url: url)
            let v3 = try EPUBParser.parse(url: url).chapters.map(ChapterWords.init)
            let mapper = PositionMigration.Mapper(legacy: v2, new: v3)
            var checked = 0, same = 0, wrong = 0
            for (c, chapter) in v2.enumerated() {
                for w in stride(from: 0, to: chapter.words.count, by: 7) {
                    let moved = mapper.map(Pos(chapter: c, word: w))
                    checked += 1
                    let landed = v3.indices.contains(moved.chapter) && v3[moved.chapter].words.indices.contains(moved.word)
                    if landed, PositionMigration.normalize(v3[moved.chapter].words[moved.word])
                        == PositionMigration.normalize(chapter.words[w]) { same += 1 } else { wrong += 1 }
                }
            }
            let identical = v2.map(\.words) == v3.map(\.words)
            report.append("\(url.lastPathComponent): v2 \(v2.count) ch / \(v2.reduce(0) { $0 + $1.words.count }) words, v3 \(v3.count) ch / \(v3.reduce(0) { $0 + $1.words.count }) words, identical \(identical), sampled \(checked), same word \(same), WRONG \(wrong)")
            #expect(checked > 0)
            #expect(wrong == 0, "\(url.lastPathComponent): \(wrong)/\(checked) v2 places moved to the wrong word")
        }
        print("EV-REALBOOKS\n" + report.joined(separator: "\n"))
    }
}

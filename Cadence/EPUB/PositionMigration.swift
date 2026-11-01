import Foundation
import SwiftData

/// A chapter reduced to what position mapping needs: which spine item it came from, and its words.
struct ChapterWords {
    let sourceID: String
    let words: [String]

    init(sourceID: String, words: [String]) {
        self.sourceID = sourceID
        self.words = words
    }

    init(_ chapter: Chapter) {
        self.init(sourceID: chapter.sourceID, words: chapter.words.map(\.text))
    }
}

/// Keeps a reader's place when the extracted text of a book changes underneath it.
///
/// A saved position (`ReadingProgress`, `Bookmark`) is `(chapterIndex, wordIndex)` into the text the
/// extractor produced when it was saved. Extraction fixes change that text (junk CSS no longer counted,
/// dropped chapters restored, `linear="no"` items skipped, comment/CDATA/attribute handling), so an
/// old index can land on the wrong word or the wrong chapter. Chapter text is not stored, so the old
/// text is rebuilt with the frozen extractor of the version the position was saved under
/// (`LegacyExtraction` = v1, `LegacyExtractionV2` = v2) and each saved position is moved onto the same
/// word of the new text (v3, the live extractor).
///
/// Which books need it: those whose positions are in an older version's coordinates. `Marker` records
/// when each version first ran and which books are already moved; each book is migrated at most once
/// per version step, the first time it is opened.
enum PositionMigration {
    struct Position: Equatable {
        var chapter: Int
        var word: Int
    }

    // MARK: Marker

    /// Which frozen extractor produced a book's saved positions.
    enum ExtractionVersion: Equatable {
        /// Before TASK-007 (`LegacyExtraction`).
        case v1
        /// The TASK-007 build (`LegacyExtractionV2`).
        case v2
    }

    /// The frozen chapters of `url` as extraction `version` produced them.
    static func legacyChapters(url: URL, version: ExtractionVersion) -> [ChapterWords] {
        switch version {
        case .v1: return LegacyExtraction.chapters(url: url)
        case .v2: return LegacyExtractionV2.chapters(url: url)
        }
    }

    /// Remembers (in UserDefaults) when each extraction version first ran and which books are already
    /// migrated to the current one. Injectable defaults keep it testable.
    struct Marker: @unchecked Sendable {
        static let standard = Marker(defaults: .standard)

        let defaults: UserDefaults
        private static let sinceKeyV2 = "epub.extraction.v2.since"
        private static let migratedKeyV2 = "epub.extraction.v2.migrated"
        private static let sinceKeyV3 = "epub.extraction.v3.since"
        private static let migratedKeyV3 = "epub.extraction.v3.migrated"

        init(defaults: UserDefaults) { self.defaults = defaults }

        /// Called by `EPUBParser.parse` before it does anything, so each stamp is older than any book
        /// the build that sets it imports and newer than every book that existed before it. A build
        /// that sets v3 also sets v2 if it is missing: the first parse of a v3 build can be the first
        /// parse ever after v1, and a book added before it is then v1, not v2.
        func stampIfNeeded(now: Date = .now) {
            if defaults.object(forKey: Self.sinceKeyV2) == nil {
                defaults.set(now.timeIntervalSince1970, forKey: Self.sinceKeyV2)
            }
            if defaults.object(forKey: Self.sinceKeyV3) == nil {
                defaults.set(now.timeIntervalSince1970, forKey: Self.sinceKeyV3)
            }
        }

        /// Whose coordinates a book's saved positions are in, or nil when they are already current.
        /// Current: moved to v3 already, or added since v3 first ran. Otherwise v2 if it was moved to
        /// v2 or added since v2 first ran (positions saved by the TASK-007 build), else v1. Nothing
        /// stamped yet means the build has not parsed anything, so every stored book is old.
        func migrationSource(bookID: UUID, addedAt: Date) -> ExtractionVersion? {
            if migrated(Self.migratedKeyV3).contains(bookID.uuidString) { return nil }
            let added = addedAt.timeIntervalSince1970
            if defaults.object(forKey: Self.sinceKeyV3) != nil, added >= defaults.double(forKey: Self.sinceKeyV3) {
                return nil
            }
            if migrated(Self.migratedKeyV2).contains(bookID.uuidString) { return .v2 }
            if defaults.object(forKey: Self.sinceKeyV2) != nil, added >= defaults.double(forKey: Self.sinceKeyV2) {
                return .v2
            }
            return .v1
        }

        /// True for a book whose positions are not in the current coordinates and not yet migrated.
        func needsMigration(bookID: UUID, addedAt: Date) -> Bool {
            migrationSource(bookID: bookID, addedAt: addedAt) != nil
        }

        func markMigrated(bookID: UUID) {
            var set = migrated(Self.migratedKeyV3)
            set.insert(bookID.uuidString)
            defaults.set(Array(set).sorted(), forKey: Self.migratedKeyV3)
        }

        private func migrated(_ key: String) -> Set<String> {
            Set(defaults.stringArray(forKey: key) ?? [])
        }
    }

    // MARK: Mapping

    /// Lowercased letters and digits only, so `Don't`, `don't` and `DON'T` compare equal and a
    /// changed entity or quote style does not break an anchor.
    static func normalize(_ word: String) -> String {
        String(word.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Moves `position` (in the legacy text) onto the same place in the new text. Pure.
    /// For several positions of one book, build a `Mapper` once and reuse it.
    static func map(_ position: Position, legacy: [ChapterWords], new: [ChapterWords]) -> Position {
        Mapper(legacy: legacy, new: new).map(position)
    }

    /// Maps positions of one book, normalizing and indexing each chapter's words only once.
    final class Mapper {
        private let legacy: [ChapterWords]
        private let new: [ChapterWords]
        private var legacyNormalized: [Int: [String]] = [:]
        private var newNormalized: [Int: (words: [String], byFirst: [String: [Int]])] = [:]

        init(legacy: [ChapterWords], new: [ChapterWords]) {
            self.legacy = legacy
            self.new = new
        }

        func map(_ position: Position) -> Position {
            guard !new.isEmpty else { return position }
            // A legacy index that was never valid is left for the reader's own range check.
            guard legacy.indices.contains(position.chapter) else { return position }

            guard let newChapter = matchingChapter(forLegacy: position.chapter) else {
                // This chapter no longer exists in reading order (a `linear="no"` item, or one that is
                // now blank). Resume at the start of the next chapter that survived, else the last one.
                for later in (position.chapter + 1)..<max(legacy.count, position.chapter + 1) {
                    if let n = matchingChapter(forLegacy: later) { return Position(chapter: n, word: 0) }
                }
                return Position(chapter: new.count - 1, word: 0)
            }
            return Position(chapter: newChapter, word: mapWord(position.word, legacyChapter: position.chapter, newChapter: newChapter))
        }

        /// The new chapter that is the same spine item as `legacy[index]`. A spine item can be listed
        /// more than once, so the n-th legacy occurrence of an id pairs with the n-th new occurrence.
        private func matchingChapter(forLegacy index: Int) -> Int? {
            let id = legacy[index].sourceID
            let rank = legacy[..<index].filter { $0.sourceID == id }.count
            var seen = 0
            for (i, chapter) in new.enumerated() where chapter.sourceID == id {
                if seen == rank { return i }
                seen += 1
            }
            return nil
        }

        private static let anchorWindows = [8, 3]
        private static let anchorLookahead = 30

        private func mapWord(_ word: Int, legacyChapter: Int, newChapter: Int) -> Int {
            let old = legacyWords(legacyChapter)
            let (new, byFirst) = newWords(newChapter)
            guard !new.isEmpty else { return 0 }
            if old == new { return min(max(0, word), new.count - 1) }

            let delta = new.count - old.count
            let clampedFallback = min(max(0, word + delta), new.count - 1)
            guard word >= 0, word < old.count else { return clampedFallback }

            func matches(window: [String]) -> [Int] {
                (byFirst[window[0]] ?? []).filter { start in
                    start + window.count <= new.count && Array(new[start..<(start + window.count)]) == window
                }
            }

            // Find a run of words at or just after the saved word that also exists in the new text.
            // Prefer the longest run, then the smallest look-ahead; among several hits take the one
            // closest to where the length change says it should be (removed junk shifts the text by
            // `delta`).
            for size in Self.anchorWindows {
                for offset in 0..<Self.anchorLookahead {
                    let start = word + offset
                    guard start + size <= old.count else { break }
                    let window = Array(old[start..<(start + size)])
                    guard window.contains(where: { !$0.isEmpty }) else { continue }
                    if let hit = Self.nearest(matches(window: window), to: start + delta) {
                        return max(0, hit - offset)
                    }
                }
            }
            // Last resort: the saved word alone.
            if !old[word].isEmpty, let hit = Self.nearest(matches(window: [old[word]]), to: word + delta) {
                return hit
            }
            return clampedFallback
        }

        private func legacyWords(_ index: Int) -> [String] {
            if let cached = legacyNormalized[index] { return cached }
            let words = legacy[index].words.map(PositionMigration.normalize)
            legacyNormalized[index] = words
            return words
        }

        private func newWords(_ index: Int) -> (words: [String], byFirst: [String: [Int]]) {
            if let cached = newNormalized[index] { return cached }
            let words = new[index].words.map(PositionMigration.normalize)
            var byFirst: [String: [Int]] = [:]
            for (i, w) in words.enumerated() { byFirst[w, default: []].append(i) }
            newNormalized[index] = (words, byFirst)
            return (words, byFirst)
        }

        private static func nearest(_ candidates: [Int], to target: Int) -> Int? {
            candidates.min { abs($0 - target) < abs($1 - target) }
        }
    }

    // MARK: Applying

    /// Rewrites a book's saved progress and every bookmark onto the new text, saves, and only THEN
    /// marks the book migrated, so a failed save leaves it to be retried on the next open.
    /// Returns the migrated reading position (nil when the book has no saved progress).
    @MainActor
    static func migrate(book: Book, legacy: [ChapterWords], new: [ChapterWords],
                        context: ModelContext, marker: Marker) -> Result<Position?, Error> {
        var mapped: Position?
        let mapper = Mapper(legacy: legacy, new: new)
        // Originals, so a failed save leaves the saved places exactly as they were (a second attempt
        // must start from legacy coordinates, not from half-migrated ones).
        let originalProgress = book.progress.map { Position(chapter: $0.chapterIndex, word: $0.wordIndex) }
        let originalBookmarks = book.bookmarks.map { Position(chapter: $0.chapterIndex, word: $0.wordIndex) }
        if let progress = book.progress {
            let p = mapper.map(Position(chapter: progress.chapterIndex, word: progress.wordIndex))
            progress.chapterIndex = p.chapter
            progress.wordIndex = p.word
            mapped = p
        }
        for bookmark in book.bookmarks {
            let p = mapper.map(Position(chapter: bookmark.chapterIndex, word: bookmark.wordIndex))
            bookmark.chapterIndex = p.chapter
            bookmark.wordIndex = p.word
        }
        do {
            try context.save()
        } catch {
            if let progress = book.progress, let o = originalProgress {
                progress.chapterIndex = o.chapter
                progress.wordIndex = o.word
            }
            for (bookmark, o) in zip(book.bookmarks, originalBookmarks) {
                bookmark.chapterIndex = o.chapter
                bookmark.wordIndex = o.word
            }
            return .failure(error)
        }
        marker.markMigrated(bookID: book.id)
        return .success(mapped)
    }
}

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
/// extractor produced when it was saved. The TASK-007 extraction fixes change that text (junk CSS no
/// longer counted, dropped chapters restored, `linear="no"` items skipped), so an old index can land
/// on the wrong word or the wrong chapter. Chapter text is not stored, so the old text is rebuilt with
/// `LegacyExtraction` and each saved position is moved onto the same word of the new text.
///
/// Which books need it: those added before the fixed build first parsed anything. `Marker` records
/// that moment; each book is migrated at most once, the first time it is opened.
enum PositionMigration {
    struct Position: Equatable {
        var chapter: Int
        var word: Int
    }

    // MARK: Marker

    /// Remembers (in UserDefaults) when the fixed extraction first ran and which books are already
    /// migrated. Injectable defaults keep it testable.
    struct Marker: @unchecked Sendable {
        static let standard = Marker(defaults: .standard)

        let defaults: UserDefaults
        private static let sinceKey = "epub.extraction.v2.since"
        private static let migratedKey = "epub.extraction.v2.migrated"

        init(defaults: UserDefaults) { self.defaults = defaults }

        /// Called by `EPUBParser.parse` before it does anything, so the stamp is older than any book
        /// the fixed build imports and newer than every book that existed before it.
        func stampIfNeeded(now: Date = .now) {
            if defaults.object(forKey: Self.sinceKey) == nil {
                defaults.set(now.timeIntervalSince1970, forKey: Self.sinceKey)
            }
        }

        /// True for a book added before the stamp (or when nothing has been stamped yet, meaning the
        /// fixed build has not parsed anything, so every stored book is old) and not yet migrated.
        func needsMigration(bookID: UUID, addedAt: Date) -> Bool {
            if migrated.contains(bookID.uuidString) { return false }
            guard defaults.object(forKey: Self.sinceKey) != nil else { return true }
            return addedAt.timeIntervalSince1970 < defaults.double(forKey: Self.sinceKey)
        }

        func markMigrated(bookID: UUID) {
            var set = migrated
            set.insert(bookID.uuidString)
            defaults.set(Array(set).sorted(), forKey: Self.migratedKey)
        }

        private var migrated: Set<String> {
            Set(defaults.stringArray(forKey: Self.migratedKey) ?? [])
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

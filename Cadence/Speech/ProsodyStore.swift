import Foundation
import CryptoKit

/// On-disk cache of completed prosody enrichment, keyed per book.
///
/// The prosody pass (Foundation Model → verified SSML) is expensive the first
/// time, so once a sentence is enriched we persist it. Re-opening the book — even
/// after relaunch — loads the enriched SSML from disk instantly, and a fully
/// enriched book never pays the model cost again. This is the "buffer once, keep
/// forever" half of the streaming design.
///
/// Layout: `<App Support>/Cadence/Prosody/<bookID>.json` — a `[sentenceHash: ssml]`
/// map. Keyed by a hash of the exact sentence text so it's robust to reordering
/// and safe if the parser ever changes sentence boundaries (a miss just re-enriches).
actor ProsodyStore {
    private let bookID: UUID
    private let fileURL: URL
    private let failuresURL: URL
    private var map: [String: String]
    /// Per sentence: how many whole passes ended with its generation failed. A failure is never
    /// cached as an answer (a transient one would poison the book), so this count is what lets
    /// a sentence that fails every time stop being retried forever: the pass stores it plain
    /// once the count reaches its cap. Persisted beside the cache so it spans launches.
    private var failedPasses: [String: Int]
    private var dirty = false
    private var failuresDirty = false
    private var lastFlush = Date.distantPast
    /// Set when the book is deleted. A bake that was in flight at that moment still reports
    /// its sentence to this store; without the flag the write would recreate the cache file.
    private var discarded = false

    /// Bump when the enrichment PROMPT changes, so stale SSML from an older prompt
    /// is discarded rather than replayed. v2 = conservative-breaks prompt.
    /// v3 = varied breath lengths (comma 150ms / semicolon 250ms / period 350ms).
    /// v4 = no model-authored breaks (PauseShaper owns every pause); emphasis only.
    /// v5 = context-aware prompt (previous/next sentence, narration/dialogue kind, [TARGET]
    /// delimiters). Also discards every v4 cache: v4 files were poisoned by the
    /// single-long-lived-session bug (context overflow made generation fail, and the failure
    /// was cached as "speaks plain"). Cached by sentence text alone, so the same sentence in
    /// a different context reuses its first result.
    /// v6 = sentence splits changed (`SentenceBoundary`: initials, closers after abbreviations,
    /// paragraph-break merge fix, "So did I. He left."). Entries are cached by sentence text, so
    /// the old splits' cached text (e.g. "Mr." alone) would otherwise linger; the library re-bakes.
    /// v7 = sentence cuts changed again (`SentenceBoundary`/`SentenceChunker`): a chunk that opens
    /// on a quote keeps it, "Jr."/"Sr." before a capital end the sentence, lone quote marks stay
    /// with their sentence. The cached text differs for those sentences, so the library re-bakes.
    /// v8 = a word's period before a digit ("He said no. 4 men left.") now ends the sentence, and an
    /// opener glued to a dash ("said\u{2014}\"Go") is kept. The cached text differs for those sentences.
    static let promptVersion = 8

    init(bookID: UUID) {
        self.bookID = bookID
        let dir = URL.prosodyDirectory
        self.fileURL = dir.appendingPathComponent("\(bookID.uuidString)-v\(Self.promptVersion).json")
        self.failuresURL = Self.failuresURL(bookID: bookID, version: Self.promptVersion, in: dir)
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.map = decoded
        } else {
            self.map = [:]
        }
        if let data = try? Data(contentsOf: failuresURL),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            self.failedPasses = decoded
        } else {
            self.failedPasses = [:]
        }
        // Best-effort cleanup of superseded caches for this book: the original
        // unversioned file and any older prompt versions.
        try? FileManager.default.removeItem(
            at: dir.appendingPathComponent("\(bookID.uuidString).json"))
        for v in 1..<Self.promptVersion {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent("\(bookID.uuidString)-v\(v).json"))
            try? FileManager.default.removeItem(at: Self.failuresURL(bookID: bookID, version: v, in: dir))
        }
    }

    /// Cached SSML for a sentence, if we've enriched it before.
    func ssml(for sentence: String) -> String? {
        map[Self.key(sentence)]
    }

    /// Whether this sentence is already enriched (background pass skips it).
    func contains(_ sentence: String) -> Bool {
        map[Self.key(sentence)] != nil
    }

    /// Record a verified SSML enrichment for a sentence. Flushed to disk at most
    /// once per second so a fast producer doesn't thrash I/O.
    func store(ssml: String, for sentence: String) {
        guard !discarded else { return }
        let key = Self.key(sentence)
        map[key] = ssml
        dirty = true
        // An answer, of any kind, supersedes the failure history.
        if failedPasses.removeValue(forKey: key) != nil { failuresDirty = true }
        flushIfDue()
    }

    /// How many passes have ended with this sentence's generation failed.
    func failedPassCount(for sentence: String) -> Int {
        failedPasses[Self.key(sentence)] ?? 0
    }

    /// One more pass ended with this sentence's generation failed; returns the new count.
    /// Persisted with the next flush.
    @discardableResult
    func recordFailedPass(for sentence: String) -> Int {
        guard !discarded else { return 0 }
        let key = Self.key(sentence)
        let count = (failedPasses[key] ?? 0) + 1
        failedPasses[key] = count
        failuresDirty = true
        return count
    }

    /// Force a write (call when a chapter/book pass completes or on teardown).
    func flush() {
        guard !discarded else { return }
        if dirty {
            do {
                try JSONEncoder().encode(map).write(to: fileURL, options: .atomic)
            } catch {
                Log.prosody.error("prosody cache not written: \(error.localizedDescription, privacy: .public)")
            }
            dirty = false
            lastFlush = .now
        }
        if failuresDirty {
            do {
                try JSONEncoder().encode(failedPasses).write(to: failuresURL, options: .atomic)
            } catch {
                Log.prosody.error("prosody failure counts not written: \(error.localizedDescription, privacy: .public)")
            }
            failuresDirty = false
        }
    }

    /// The book was deleted: forget everything, remove the cache file, and ignore any write
    /// that is still on its way.
    func discard() {
        discarded = true
        map = [:]
        failedPasses = [:]
        dirty = false
        failuresDirty = false
        Self.removeCache(bookID: bookID)
    }

    /// Remove every cache file of a book (current and superseded prompt versions). For a book
    /// deleted before its store was opened this launch.
    nonisolated static func removeCache(bookID: UUID) {
        let dir = URL.prosodyDirectory
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(bookID.uuidString).json"))
        for v in 1...promptVersion {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(bookID.uuidString)-v\(v).json"))
            try? FileManager.default.removeItem(at: failuresURL(bookID: bookID, version: v, in: dir))
        }
    }

    private nonisolated static func failuresURL(bookID: UUID, version: Int, in dir: URL) -> URL {
        dir.appendingPathComponent("\(bookID.uuidString)-v\(version)-failures.json")
    }

    private func flushIfDue() {
        // Actors have no wall-clock throttle primitive; approximate by comparing
        // timestamps. (Date.now is fine here — not on the resume-sensitive path.)
        if Date.now.timeIntervalSince(lastFlush) > 1.0 { flush() }
    }

    /// Lowercase hex SHA-256 of the trimmed sentence. The on-disk map is keyed by this string, so the
    /// output must never change. Hex comes from a lookup table: `String(format:)` per byte cost ~17 us
    /// a key (host, -O), ~36x slower, and the pass calls this several times per sentence.
    static func key(_ sentence: String) -> String {
        let normalized = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}

extension URL {
    static var prosodyDirectory: URL {
        let dir = appSupportDirectory.appendingPathComponent("Prosody", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

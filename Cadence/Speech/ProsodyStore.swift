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
    private var map: [String: String]
    private var dirty = false
    private var lastFlush = Date.distantPast

    /// Bump when the enrichment PROMPT changes, so stale SSML from an older prompt
    /// is discarded rather than replayed. v2 = conservative-breaks prompt.
    /// v3 = varied breath lengths (comma 150ms / semicolon 250ms / period 350ms).
    /// v4 = no model-authored breaks (PauseShaper owns every pause); emphasis only.
    /// v5 = context-aware prompt (previous/next sentence, narration/dialogue kind, [TARGET]
    /// delimiters). Also discards every v4 cache: v4 files were poisoned by the
    /// single-long-lived-session bug (context overflow made generation fail, and the failure
    /// was cached as "speaks plain"). Cached by sentence text alone, so the same sentence in
    /// a different context reuses its first result.
    static let promptVersion = 5

    init(bookID: UUID) {
        self.bookID = bookID
        let dir = URL.prosodyDirectory
        self.fileURL = dir.appendingPathComponent("\(bookID.uuidString)-v\(Self.promptVersion).json")
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            self.map = decoded
        } else {
            self.map = [:]
        }
        // Best-effort cleanup of superseded caches for this book: the original
        // unversioned file and any older prompt versions.
        try? FileManager.default.removeItem(
            at: dir.appendingPathComponent("\(bookID.uuidString).json"))
        for v in 1..<Self.promptVersion {
            try? FileManager.default.removeItem(
                at: dir.appendingPathComponent("\(bookID.uuidString)-v\(v).json"))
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
        map[Self.key(sentence)] = ssml
        dirty = true
        flushIfDue()
    }

    /// Force a write (call when a chapter/book pass completes or on teardown).
    func flush() {
        guard dirty else { return }
        if let data = try? JSONEncoder().encode(map) {
            try? data.write(to: fileURL, options: .atomic)
        }
        dirty = false
        lastFlush = .now
    }

    private func flushIfDue() {
        // Actors have no wall-clock throttle primitive; approximate by comparing
        // timestamps. (Date.now is fine here — not on the resume-sensitive path.)
        if Date.now.timeIntervalSince(lastFlush) > 1.0 { flush() }
    }

    private static func key(_ sentence: String) -> String {
        let normalized = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.compactMap { String(format: "%02x", $0) }.joined()
    }
}

extension URL {
    static var prosodyDirectory: URL {
        let dir = appSupportDirectory.appendingPathComponent("Prosody", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

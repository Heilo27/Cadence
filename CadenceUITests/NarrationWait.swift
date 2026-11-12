import XCTest

/// How long UI tests wait for narration, shared so no test carries its own guess.
///
/// On a fresh simulator the first utterance starts 15-20 s after Play and then reads about 3.3 words a second
/// (TASK-027 round 4, Worf), so 45 or 60 s was too tight and the tests skipped instead of running. A test that needs
/// narration has to wait for it, and fails (never skips) when it does not come.
enum NarrationWait {
    /// Upper bound for narration to have spoken the words a test needs.
    static let allowance: TimeInterval = 150
    /// Words a second the simulator voice manages, measured; an upper bound for "how far may narration move on its own".
    static let wordsPerSecondCeiling: Double = 6

    /// Polls `read` every 2 s until it returns a word at or beyond `target`, or the allowance runs out.
    /// Returns the last word read (below `target` only on timeout, which the caller asserts).
    static func spokenWord(reaching target: Int, from start: Int, read: () -> Int?) -> Int {
        var spoken = start
        let end = Date().addingTimeInterval(allowance)
        while Date() < end, spoken < target {
            sleep(2)
            if let w = read() { spoken = w }
        }
        return spoken
    }

    /// The furthest forward narration can honestly get in `seconds` from `word`, with slack for the read itself.
    static func furthest(from word: Int, over seconds: TimeInterval) -> Int {
        word + Int(seconds * wordsPerSecondCeiling) + 15
    }
}

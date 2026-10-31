import Foundation

/// Rolling speed of the narration pass, so real on-device throughput can be measured against
/// speech rate (a listener at 1x consumes roughly 10 to 12 sentences a minute). Only sentences
/// the model actually generated are recorded: cache hits cost nothing and would flatter the
/// numbers. A pure value type with an injected clock so the arithmetic is testable.
struct ProsodyBakeMeter {
    struct Snapshot: Equatable {
        /// Sentences generated in the last `window` seconds, scaled to a minute.
        var sentencesPerMinute: Double
        /// Mean generation time over the last `recentCount` sentences.
        var averageMilliseconds: Double
        /// Sentences generated since the meter started.
        var total: Int
    }

    static let window: TimeInterval = 60
    static let recentCount = 50

    private var stamps: [Date] = []
    private var recent: [Double] = []
    private(set) var total = 0

    mutating func record(milliseconds: Double, at now: Date) {
        total += 1
        stamps.append(now)
        stamps.removeAll { now.timeIntervalSince($0) > Self.window }
        recent.append(milliseconds)
        if recent.count > Self.recentCount { recent.removeFirst(recent.count - Self.recentCount) }
    }

    func snapshot(at now: Date) -> Snapshot {
        let live = stamps.filter { now.timeIntervalSince($0) <= Self.window }
        // Rate needs a span: with fewer than two samples there is none, so report zero rather
        // than an invented figure. Until a full window has elapsed the span is what we have.
        var rate = 0.0
        if live.count >= 2, let first = live.first {
            let span = max(now.timeIntervalSince(first), 1)
            rate = Double(live.count) / span * 60
        }
        let mean = recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count)
        return Snapshot(sentencesPerMinute: rate, averageMilliseconds: mean, total: total)
    }
}

import Foundation

enum HDAudioEdges {
    static let windowSeconds = 0.01
    static let fadeSeconds = 0.008
    static let headMargin = 0.02
    static let tailMargin = 0.06
    static let activeFraction: Float = 0.04
    static let activeFloor: Float = 0.003
    static let shortSentenceWords = 5
    static let strayMaxSeconds = 0.3
    static let strayMinGapSeconds = 0.15
    static let minSpeechAfterStray = 0.2

    static func clean(_ samples: [Float], sampleRate: Double, text: String) -> [Float] {
        guard !samples.isEmpty, sampleRate > 0 else { return samples }
        let window = max(1, Int(windowSeconds * sampleRate))
        let clusters = speechClusters(samples, window: window, sampleRate: sampleRate)
        guard !clusters.isEmpty else { return faded(samples, sampleRate: sampleRate) }

        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var kept = clusters
        if words.count < shortSentenceWords, kept.count >= 2 {
            let head = kept[0], rest = kept[1...]
            if span(head, window: window, sampleRate: sampleRate) <= strayMaxSeconds,
               !endsInPause(words.first),
               speech(rest, window: window, sampleRate: sampleRate) >= minSpeechAfterStray {
                kept.removeFirst()
            }
        }
        if words.count < shortSentenceWords, kept.count >= 2 {
            let tail = kept[kept.count - 1], rest = kept.dropLast()
            if span(tail, window: window, sampleRate: sampleRate) <= strayMaxSeconds,
               !endsInPause(words.count >= 2 ? words[words.count - 2] : nil),
               speech(rest, window: window, sampleRate: sampleRate) >= minSpeechAfterStray {
                kept.removeLast()
            }
        }
        let first = kept[0]
        let last = kept[kept.count - 1]

        let start = max(0, first.lowerBound * window - Int(headMargin * sampleRate))
        let end = min(samples.count, last.upperBound * window + Int(tailMargin * sampleRate))
        let minimum = max(0.1, 0.08 * Double(max(1, words.count)))
        guard end > start, Double(end - start) / sampleRate >= minimum else {
            return faded(samples, sampleRate: sampleRate)
        }
        return faded(Array(samples[start..<end]), sampleRate: sampleRate)
    }

    static func faded(_ samples: [Float], sampleRate: Double) -> [Float] {
        let n = min(Int(fadeSeconds * sampleRate), samples.count / 2)
        guard n > 0 else { return samples }
        var out = samples
        for i in 0..<n {
            let gain = Float(i) / Float(n)
            out[i] *= gain
            out[out.count - 1 - i] *= gain
        }
        return out
    }

    private static func speechClusters(_ samples: [Float], window: Int, sampleRate: Double) -> [Range<Int>] {
        let count = (samples.count + window - 1) / window
        var peaks = [Float](repeating: 0, count: count)
        var overall: Float = 0
        for w in 0..<count {
            let lo = w * window, hi = min(samples.count, lo + window)
            var p: Float = 0
            for i in lo..<hi { p = max(p, abs(samples[i])) }
            peaks[w] = p
            overall = max(overall, p)
        }
        let threshold = max(activeFloor, activeFraction * overall)
        let maxGap = Int(strayMinGapSeconds / windowSeconds)
        var clusters: [Range<Int>] = []
        var start: Int?
        var lastActive = 0
        for w in 0..<count {
            guard peaks[w] > threshold else { continue }
            if let s = start {
                if w - lastActive > maxGap {
                    clusters.append(s..<(lastActive + 1))
                    start = w
                }
            } else {
                start = w
            }
            lastActive = w
        }
        if let s = start { clusters.append(s..<(lastActive + 1)) }
        return clusters
    }

    private static func span(_ cluster: Range<Int>, window: Int, sampleRate: Double) -> Double {
        Double(cluster.count * window) / sampleRate
    }

    private static func speech(_ clusters: ArraySlice<Range<Int>>, window: Int, sampleRate: Double) -> Double {
        clusters.reduce(0) { $0 + span($1, window: window, sampleRate: sampleRate) }
    }

    private static func endsInPause(_ word: String?) -> Bool {
        guard let word else { return false }
        let closers = CharacterSet(charactersIn: "\"'\u{201D}\u{2019})]")
        var scalars = Substring(word).unicodeScalars
        while let last = scalars.last, closers.contains(last) { scalars.removeLast() }
        guard let last = scalars.last else { return false }
        return !CharacterSet.alphanumerics.contains(last)
    }
}

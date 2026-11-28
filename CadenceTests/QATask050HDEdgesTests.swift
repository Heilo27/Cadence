import Testing
import Foundation
@testable import Cadence

private let rate = 24_000.0

private func tone(_ seconds: Double, amplitude: Float = 0.4) -> [Float] {
    (0..<Int(seconds * rate)).map { i in i == 0 ? amplitude : Float(sin(Double(i) * 0.31)) * amplitude }
}

private func quiet(_ seconds: Double) -> [Float] {
    [Float](repeating: 0, count: Int(seconds * rate))
}

private func audibleRuns(_ buffer: [Float], threshold: Float = 0.05, mergeQuietWindows: Int = 10) -> [Range<Int>] {
    let window = Int(0.01 * rate)
    var runs: [Range<Int>] = []
    var start: Int?
    var lastLoud = 0
    var index = 0
    var w = 0
    while index < buffer.count {
        let end = min(buffer.count, index + window)
        let peak = buffer[index..<end].reduce(Float(0)) { max($0, abs($1)) }
        if peak > threshold {
            if let s = start, w - lastLoud > mergeQuietWindows {
                runs.append(s..<(lastLoud + 1))
                start = w
            } else if start == nil {
                start = w
            }
            lastLoud = w
        }
        index = end
        w += 1
    }
    if let s = start { runs.append(s..<(lastLoud + 1)) }
    return runs.map { ($0.lowerBound * window)..<($0.upperBound * window) }
}

private func seconds(_ r: Range<Int>) -> Double { Double(r.count) / rate }

@Suite struct QATask050EdgeTrimTests {

    @Test func aStrayBurstBeforeAThreeWordHeadingIsRemovedAndTheHeadingStartsNearTheFront() {
        let raw = tone(0.2) + quiet(0.3) + tone(0.9) + quiet(0.2)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Chapter thirty two")
        let runs = audibleRuns(out)
        #expect(runs.count == 1)
        #expect(out.count >= Int(0.95 * rate) && out.count <= Int(1.05 * rate))
        #expect(abs(out[0]) < 0.001)
    }

    @Test func aStrayBurstAfterAFourWordSentenceIsRemoved() {
        let raw = quiet(0.1) + tone(1.2) + quiet(0.25) + tone(0.15)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Four five six seven")
        #expect(audibleRuns(out).count == 1)
        #expect(out.count <= Int(1.4 * rate))
    }

    @Test func aFiveWordSentenceKeepsAnEarlyBurstBecauseTheRuleIsUnderFiveWords() {
        let raw = tone(0.2) + quiet(0.3) + tone(1.5) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "One two three four five")
        #expect(audibleRuns(out).count == 2)
    }

    @Test func aFourWordSentenceWithTheSameShapeLosesTheEarlyBurst() {
        let raw = tone(0.2) + quiet(0.3) + tone(1.5) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "One two three four")
        #expect(audibleRuns(out).count == 1)
    }

    @Test func aTwoWordSentenceWithACommaKeepsBothWordsAcrossTheirPause() {
        let raw = quiet(0.05) + tone(0.3) + quiet(0.25) + tone(0.4) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Yes, sir.")
        #expect(audibleRuns(out).count == 2)
        #expect(out.count >= Int(0.95 * rate))
    }

    @Test func aWordLongerThanTheStrayLimitIsNeverTreatedAsStray() {
        let raw = tone(0.5) + quiet(0.3) + tone(0.5) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Hello world")
        #expect(audibleRuns(out).count == 2)
    }

    @Test func aGapShorterThanTheStrayGapIsOneUtteranceNotAStrayBurst() {
        let raw = tone(0.2) + quiet(0.12) + tone(0.6) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Chapter thirty two")
        #expect(out.count >= Int(0.9 * rate))
        let runs = audibleRuns(out, mergeQuietWindows: 14)
        #expect(runs.count == 1)
        #expect(seconds(runs[0]) >= 0.9)
    }

    @Test func aSingleWordSentenceEndingInAFullStopStillDropsTheStrayAndKeepsTheWord() {
        let raw = tone(0.25) + quiet(0.3) + tone(0.25) + quiet(0.2)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "No.")
        let runs = audibleRuns(out)
        #expect(runs.count == 1)
        #expect(out.count <= Int(0.5 * rate))
        #expect(seconds(runs[0]) >= 0.2)
    }

    @Test func aSingleUnpunctuatedWordKeepsItselfAfterAStrayBurst() {
        let raw = tone(0.2) + quiet(0.3) + tone(0.4) + quiet(0.2)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Prologue")
        let runs = audibleRuns(out)
        #expect(runs.count == 1)
        #expect(out.count <= Int(0.6 * rate))
    }

    @Test func allSilentBufferComesBackSameLengthAndAllZero() {
        let out = HDAudioEdges.clean(quiet(1.0), sampleRate: rate, text: "Chapter thirty two")
        #expect(out.count == 24_000)
        #expect(out.allSatisfy { $0 == 0 })
    }

    @Test func emptyBufferComesBackEmpty() {
        #expect(HDAudioEdges.clean([], sampleRate: rate, text: "Hi").isEmpty)
    }

    @Test func zeroSampleRateReturnsTheInputUntouched() {
        let raw: [Float] = [0.5, 0.5, 0.5]
        #expect(HDAudioEdges.clean(raw, sampleRate: 0, text: "Hi") == raw)
    }

    @Test func aBufferShorterThanTheFadeIsRampedFromZeroToZeroWithoutOvershoot() {
        let raw = [Float](repeating: 0.5, count: 100)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Hi")
        #expect(out.count == 100)
        #expect(out[0] == 0)
        #expect(out[99] == 0)
        #expect(out.allSatisfy { $0 >= 0 && $0 <= 0.5 })
        #expect(abs(out[25] - 0.5 * 25 / 50) < 1e-6)
        #expect(abs(out[74] - 0.5 * 25 / 50) < 1e-6)
    }

    @Test func fadeIsLinearOverEightMillisecondsAtBothEdges() {
        let raw = [Float](repeating: 0.5, count: 24_000)
        let out = HDAudioEdges.faded(raw, sampleRate: rate)
        #expect(out[0] == 0)
        #expect(abs(out[96] - 0.25) < 1e-6)
        #expect(abs(out[191] - 0.5 * 191 / 192) < 1e-6)
        #expect(out[192] == 0.5)
        #expect(out[23_999] == 0)
        #expect(abs(out[23_999 - 96] - 0.25) < 1e-6)
        #expect(out[23_999 - 192] == 0.5)
        #expect(out[12_000] == 0.5)
    }

    @Test func aTwoSampleBufferIsZeroedAtBothEnds() {
        #expect(HDAudioEdges.faded([0.5, 0.5], sampleRate: rate) == [0, 0])
    }

    @Test func aOneSampleBufferHasNothingToFade() {
        #expect(HDAudioEdges.faded([0.5], sampleRate: rate) == [0.5])
    }

    @Test func trimmedSpeechStartsTwentyMillisecondsAfterTheBufferStart() {
        let raw = quiet(0.5) + tone(0.6) + quiet(0.5)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Hello")
        let firstLoud = out.firstIndex { abs($0) > 0.05 } ?? -1
        #expect(firstLoud >= 480 && firstLoud <= 480 + 200)
        #expect(out.count >= Int(0.6 * rate) + 480 + 1_400 && out.count <= Int(0.6 * rate) + 480 + 1_460 + 240)
    }

    @Test func aRealQuietOnsetThatLeadsIntoSpeechSurvivesHeadTrimming() {
        let softOnset = (0..<Int(0.06 * rate)).map { i in Float(sin(Double(i) * 0.5)) * 0.012 }
        let raw = quiet(0.3) + softOnset + tone(0.6) + quiet(0.3)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Thank you")
        let quietLead = Int(0.02 * rate)
        let onsetSurvives = out.prefix(quietLead + Int(0.05 * rate)).contains { abs($0) > 0.005 }
        withKnownIssue("TASK-050 QA: onset below 4% of peak is cut beyond the 20 ms head margin") {
            #expect(out.count >= Int(0.66 * rate) + quietLead + 1_400)
            #expect(onsetSurvives)
        }
    }

    @Test func realWordsSeparatedByAnUnpunctuatedPauseAreKept() {
        let raw = tone(0.25) + quiet(0.2) + tone(0.3) + quiet(0.2)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Yes sir")
        withKnownIssue("TASK-050 QA: documented AC10 limit, a short word beside a gap over 150 ms is dropped") {
            #expect(audibleRuns(out).count == 2)
        }
    }

    @Test func aLongRealSentenceKeepsItsInnerPauseAndEveryWord() {
        let raw = quiet(0.1) + tone(0.4) + quiet(0.3) + tone(2.0) + quiet(0.3) + tone(0.2) + quiet(0.1)
        let out = HDAudioEdges.clean(raw, sampleRate: rate, text: "Well said he as he left the room")
        #expect(audibleRuns(out).count == 3)
    }
}

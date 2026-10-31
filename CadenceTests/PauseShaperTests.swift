import Testing
import Foundation
@testable import Cadence

/// PauseShaper owns every pause the reader makes. These pin the rules that
/// PauseLab measured: model breaks are dropped, only the pauses the engine gets
/// wrong are authored, and no word is ever touched.
struct PauseShaperTests {

    private func shaped(_ text: String) -> String { PauseShaper.shape("<speak>\(text)</speak>") }
    private func breaks(_ s: String) -> [String] {
        let re = try! NSRegularExpression(pattern: "<break time=\"(\\d+)ms\"/>")
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { String(s[Range($0.range(at: 1), in: s)!]) }
    }

    @Test func modelBreaksAreDropped() {
        let out = PauseShaper.shape("<speak>He paused, <break time=\"900ms\"/> then spoke. <break strength=\"strong\"/>Done.</speak>")
        #expect(breaks(out).isEmpty)
        #expect(!out.contains("  "))
    }

    @Test func commaAndPeriodGetNoBreak() {
        // The engine's own pause is right at a comma; sentence gaps are utterance delays.
        #expect(breaks(shaped("Well, it was late. Very late.")).isEmpty)
    }

    @Test func semicolonAndColonGetBreak() {
        #expect(breaks(shaped("The house was quiet; the road was empty")) == ["\(PauseShaper.Timing.semicolonColonMS)"])
        #expect(breaks(shaped("Three rules: be kind and early")) == ["\(PauseShaper.Timing.semicolonColonMS)"])
    }

    @Test func ellipsisGetsBreak() {
        #expect(breaks(shaped("He waited\u{2026} and then left")) == ["\(PauseShaper.Timing.ellipsisMS)"])
        #expect(breaks(shaped("He waited... and then left")) == ["\(PauseShaper.Timing.ellipsisMS)"])
    }

    @Test func trailingPunctuationAtTheEndGetsNoBreak() {
        #expect(breaks(shaped("It ended;")).isEmpty)
        #expect(breaks(shaped("It ended\u{2026}")).isEmpty)
    }

    @Test func entitiesAndClockTimesAreUntouched() {
        let out = shaped("Tom &amp; Jerry met at 3:30 sharp")
        #expect(breaks(out).isEmpty)
        #expect(out.contains("&amp;"))
        #expect(out.contains("3:30"))
    }

    @Test func longRunOnGetsOneBreathBeforeAClauseOpener() {
        let text = "In my younger and more vulnerable years my father gave me some advice that I have been turning over in my mind ever since"
        let out = shaped(text)
        #expect(breaks(out) == ["\(PauseShaper.Timing.breathMS)"])
        #expect(out.contains("<break time=\"160ms\"/>that"))
    }

    @Test func shortSentenceGetsNoBreath() {
        #expect(breaks(shaped("He left because it was late and nobody cared")).isEmpty)
    }

    @Test func breathNeverLandsNearAnEnd() {
        // 'and' is a clause opener but sits inside the margin at both ends.
        let text = "and one two three four five six seven eight nine ten eleven twelve thirteen fourteen and"
        #expect(breaks(shaped(text)).isEmpty)
    }

    @Test func existingPunctuationPausesCountTowardRunLength() {
        let text = "One two three four five six, seven eight nine ten eleven twelve and thirteen"
        #expect(breaks(shaped(text)).isEmpty)
    }

    @Test func shapingIsIdempotent() {
        let once = shaped("The house was quiet; the road, which ran north, was empty and he wondered whether anyone would come before the snow fell on the hills tonight")
        #expect(PauseShaper.shape(once) == once)
    }

    @Test func outputPassesProsodyGuard() {
        let original = "The house was quiet; the road was empty\u{2026} and he wondered whether anyone would ever come back before the winter snow fell on the hills."
        let out = shaped(original)
        #expect(!breaks(out).isEmpty)
        #expect(ProsodyGuard.isValidAnnotation(original: original, enriched: out))
    }

    @Test func emphasisSurvives() {
        let out = PauseShaper.shape("<speak>It was <emphasis level=\"moderate\">never</emphasis> going to work.</speak>")
        #expect(out.contains("<emphasis level=\"moderate\">never</emphasis>"))
    }

    // MARK: Boundary delays

    @Test func boundaryDelaysHitTheirTargets() {
        let t = PauseShaper.Timing.self
        func total(_ b: PauseShaper.Boundary) -> TimeInterval {
            b.delay > 0 ? t.queueGap + t.delayOverhead + b.delay : t.queueGap
        }
        #expect(abs(total(.sentence) - t.sentenceTarget) < 0.001)
        #expect(abs(total(.paragraph) - t.paragraphTarget) < 0.001)
        #expect(abs(total(.scene) - t.sceneTarget) < 0.001)
    }

    @Test func boundaryDelaysAreOrderedAndNoneIsZero() {
        #expect(PauseShaper.Boundary.none.delay == 0)
        #expect(PauseShaper.Boundary.sentence.delay > 0)
        #expect(PauseShaper.Boundary.sentence.delay < PauseShaper.Boundary.paragraph.delay)
        #expect(PauseShaper.Boundary.paragraph.delay < PauseShaper.Boundary.scene.delay)
    }

    @Test func delayNeverGoesNegative() {
        #expect(PauseShaper.Timing.delay(forTarget: 0.1) == 0)
    }
}

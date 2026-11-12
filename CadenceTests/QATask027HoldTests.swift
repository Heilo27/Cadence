import Testing
import SwiftUI
import UIKit
@testable import Cadence

/// TASK-027 blind QA (Worf): the touch-and-hold guard (`ReaderChromeModel.longPressMovesPlace`) and the
/// VoiceOver "Read from here" action (FRD-reader RDR-1 AC3, AC5; RDR-2 AC5). Expected values are literals.
@MainActor
struct QATask027HoldGuardTests {
    private let t0 = ContinuousClock.now
    private func at(_ ms: Int) -> ContinuousClock.Instant { t0 + .milliseconds(ms) }
    private func opened() -> ReaderChromeModel {
        let m = ReaderChromeModel(); m.contentAppeared(now: t0); return m
    }

    /// OC-027-W1 · RDR-1 AC3 · class:happy
    /// Given a page at rest and a finger that went down and stayed, when the hold completes, then it moves the place.
    /// Red if: the guard is inverted or always false (a hold never moves the place).
    @Test func aHoldOnAPageAtRestMovesThePlace() {
        let m = opened()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W2 · RDR-1 AC3 · class:negative
    /// Given the finger is dragging the page, when a hold completes, then it moves nothing.
    /// Red if: the `inMotion` term is dropped from the guard.
    @Test func aHoldWhileTheFingerIsDraggingMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5000))
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5100))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W3 · RDR-1 AC3 · class:negative
    /// Given the page is coasting after a fling, when a hold completes, then it moves nothing.
    /// Red if: the `inMotion` term is dropped from the guard.
    @Test func aHoldWhileThePageCoastsMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5000))
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(5100))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W4 · RDR-1 AC3 · class:negative
    /// Given the finger that caught a coasting page is still down, when a hold completes, then it moves nothing.
    /// Red if: the `touchStoppedFling` term is dropped from the guard.
    @Test func aHoldByTheFingerThatCaughtAFlingMovesNothing() {
        let m = opened()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        #expect(m.longPressMovesPlace() == false)
    }

    /// OC-027-W5 · RDR-1 AC3 · class:boundary
    /// Given a catch that lifted and a fresh touch afterwards, when that touch holds, then it moves the place
    /// (the catch refusal lasts one touch only).
    /// Red if: the catch flag outlives the touch that caught the fling.
    @Test func aFreshHoldAfterACaughtFlingHasLiftedMovesThePlace() {
        let m = opened()
        m.scrollPhaseChanged(from: .interacting, to: .decelerating, now: at(4000))
        m.scrollPhaseChanged(from: .decelerating, to: .tracking, now: at(4500))
        m.scrollPhaseChanged(from: .tracking, to: .idle, now: at(4600))
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(9000))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W6 · RDR-1 AC3 · class:boundary
    /// Given a drag that has just lifted (page idle, motion stamped 1 ms ago) and a new touch, when it holds, then it
    /// moves the place: a hold needs no quiet window, it already lasted half a second.
    /// Red if: a quiet-window check is added to the hold.
    @Test func aHoldNeedsNoQuietWindowAfterAScroll() {
        let m = opened()
        m.scrollPhaseChanged(from: .tracking, to: .interacting, now: at(5000))
        m.scrollPhaseChanged(from: .interacting, to: .idle, now: at(5100))
        m.scrollPhaseChanged(from: .idle, to: .tracking, now: at(5101))
        #expect(m.longPressMovesPlace() == true)
    }

    /// OC-027-W7 · RDR-1 AC3 · class:negative
    /// Given the bars are hidden or showing, when a hold completes, then the bars are exactly as they were and the
    /// pending countdown is untouched.
    /// Red if: the hold path toggles the bars or restarts the countdown.
    @Test func aHoldLeavesTheBarsAndTheirCountdownAlone() {
        let shown = opened()
        let deadline = shown.idleDeadline
        let token = shown.idleToken
        _ = shown.longPressMovesPlace()
        #expect(shown.isShown == true)
        #expect(shown.idleDeadline == deadline)
        #expect(shown.idleToken == token)

        let hidden = opened()
        hidden.idleElapsed(now: at(3000))
        _ = hidden.longPressMovesPlace()
        #expect(hidden.isShown == false)
        #expect(hidden.idleDeadline == nil)
    }
}

/// The VoiceOver path: hosts the real `HighlightedTextView` and reads its accessibility tree, the same tree
/// VoiceOver walks, then performs the "Read from here" action it finds.
@MainActor
struct QATask027VoiceOverActionTests {
    private func chapter(_ paragraphs: [String]) -> Chapter {
        var text = ""
        var words: [WordToken] = []
        var id = 0
        for (i, p) in paragraphs.enumerated() {
            if i > 0 { text += "\n\n" }
            var start = text.endIndex
            text += p
            var cursor = p.startIndex
            _ = start
            while cursor < p.endIndex {
                let end = p[cursor...].firstIndex(of: " ") ?? p.endIndex
                let off = text.distance(from: text.startIndex, to: text.endIndex) - p.count
                let lo = text.index(text.startIndex, offsetBy: off + p.distance(from: p.startIndex, to: cursor))
                let hi = text.index(text.startIndex, offsetBy: off + p.distance(from: p.startIndex, to: end))
                words.append(WordToken(id: id, text: String(p[cursor..<end]), range: lo..<hi))
                id += 1
                cursor = end < p.endIndex ? p.index(after: end) : p.endIndex
            }
            start = text.endIndex
        }
        return Chapter(title: "T", plainText: text, words: words)
    }

    /// SwiftUI only builds its accessibility tree once an assistive client is attached; XCUITest does this by flipping
    /// the automation switch, so do the same here (the symbols are in libAccessibility, resolved at runtime).
    private static func enableAccessibilityTree() {
        guard let h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) else { return }
        for name in ["_AXSSetAutomationEnabled", "_AXSAutomationSetEnabled", "_AXSApplicationAccessibilitySetEnabled"] {
            if let sym = dlsym(h, name) {
                typealias F = @convention(c) (Bool) -> Void
                unsafeBitCast(sym, to: F.self)(true)
            }
        }
    }

    private func customActions(in node: Any, depth: Int = 0, into out: inout [(String, UIAccessibilityCustomAction)], seen: inout Set<ObjectIdentifier>) {
        if depth > 40 { return }
        if let o = node as? NSObject {
            guard seen.insert(ObjectIdentifier(o)).inserted else { return }
            for a in o.accessibilityCustomActions ?? [] { out.append((a.name, a)) }
            for child in (o.accessibilityElements ?? []) { customActions(in: child, depth: depth + 1, into: &out, seen: &seen) }
            if let v = o as? UIView { for s in v.subviews { customActions(in: s, depth: depth + 1, into: &out, seen: &seen) } }
            let n = o.accessibilityElementCount()
            if n != NSNotFound, n > 0 && n < 500 {
                for i in 0..<n { if let e = o.accessibilityElement(at: i) { customActions(in: e, depth: depth + 1, into: &out, seen: &seen) } }
            }
        }
    }

    /// OC-027-V1 · RDR-1 AC5 · class:happy
    /// Given a chapter of three paragraphs on screen, when the accessibility tree is read, then each paragraph offers
    /// "Read from here", and performing the one on the second paragraph reports ITS first word (5), not another's.
    /// Red if: the action is removed, renamed, or wired to the wrong word.
    @Test func eachParagraphOffersReadFromHereAndItMovesToThatParagraph() async throws {
        let ch = chapter(["alpha beta gamma delta epsilon", "one two three", "red green blue yellow"])
        var tapped = 0
        var longPressed: [Int] = []
        var read: [Int] = []
        let view = HighlightedTextView(chapter: ch, highlightedTokenIndex: -1, settings: ReaderSettings(),
                                       onTap: { tapped += 1 },
                                       onLongPressWord: { longPressed.append($0) },
                                       onReadFromWord: { read.append($0) })
        Self.enableAccessibilityTree()
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(800))
        host.view.layoutIfNeeded()

        var found: [(String, UIAccessibilityCustomAction)] = []
        var seen = Set<ObjectIdentifier>()
        customActions(in: host.view as Any, into: &found, seen: &seen)
        let readFromHere = found.filter { $0.0 == "Read from here" }
        #expect(readFromHere.count == 3, "found actions: \(found.map(\.0))")
        if readFromHere.count == 3 {
            _ = readFromHere[1].1.actionHandler?(readFromHere[1].1)
            #expect(read == [5])
            #expect(longPressed.isEmpty)
            #expect(tapped == 0)
        }
    }
}

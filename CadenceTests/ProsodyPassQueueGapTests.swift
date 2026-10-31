import Testing
import Foundation
@testable import Cadence

/// Gaps in `ProsodyPassQueueTests` found by mutation: behaviours whose mutation survived the
/// original suite. Each test names the change that turns it red (OC = TASK-001 AC).
@MainActor
struct ProsodyPassQueueGapTests {

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    @MainActor private struct Rig {
        let pass: ProsodyPassCoordinator
        let model: ScriptedModel
        let ids: [String: UUID]
        init(books: [String: Int], delay: Duration = .zero) {
            let ids = Dictionary(uniqueKeysWithValues: books.keys.map { ($0, UUID()) })
            let byID = Dictionary(uniqueKeysWithValues: books.map { (ids[$0.key]!, ($0.key, $0.value)) })
            let model = ScriptedModel([.reply(ProsodyPassQueueGapTests.good)], respondDelay: delay)
            let suite = "ProsodyPassQueueGapTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defaults.removePersistentDomain(forName: suite)
            self.pass = ProsodyPassCoordinator(
                throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                baker: ProsodyBaker(makeSession: model.makeSession),
                availability: { true },
                sentenceSource: { id in
                    guard let (name, count) = byID[id] else { return nil }
                    let s = (0..<count).map { (text: "Hello there, friend \(name) number \($0).", context: ProsodyContext.standalone) }
                    return (s, (0..<count).map { .init(chapter: 0, token: $0 * 10) })
                })
            self.model = model
            self.ids = ids
        }
        var asked: [(book: String, index: Int)] {
            model.prompts.compactMap { p in
                guard let m = p.firstMatch(of: /friend (\w+) number (\d+)/) else { return nil }
                return (String(m.1), Int(m.2)!)
            }
        }
        func entry(_ name: String, daysAgo: Double) -> ProsodyPassCoordinator.Entry {
            .init(id: ids[name]!, recency: Date(timeIntervalSinceNow: -daysAgo * 86_400))
        }
    }

    private func wait(_ condition: @MainActor () -> Bool, _ what: String) async {
        for _ in 0..<1000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(what)")
    }

    /// OC AC5: a book imported WHILE the pass is mid-run joins that run and is baked.
    /// given a pass baking book "a" / when "imported" is enqueued mid-run / then it is baked,
    /// all 7 sentences asked exactly once, and both books are marked done.
    /// Red if: `enqueue` ignores new entries while a run is in flight (the existing import test
    /// only enqueues after the pass is idle, so it cannot see this).
    @Test func bookImportedMidRunJoinsTheRunningPass() async {
        let rig = Rig(books: ["a": 5, "imported": 2], delay: .milliseconds(15))
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 3)])
        await wait({ rig.model.prompts.count >= 2 }, "baking of a to start")
        #expect(rig.pass.hasPendingWork)

        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 3), rig.entry("imported", daysAgo: 9)])
        await rig.pass.waitUntilIdle()

        #expect(rig.pass.isBaked(rig.ids["imported"]!))
        #expect(rig.pass.isBaked(rig.ids["a"]!))
        #expect(rig.asked.count == 7)                               // 5 + 2, nothing twice
        #expect(Set(rig.asked.filter { $0.book == "imported" }.map(\.index)) == [0, 1])
    }

    /// OC AC4: HD speech that STARTS mid-book pauses the pass at the next sentence.
    /// given a pass baking / when HD synthesis turns on after 2 sentences / then no further
    /// prompt is sent while it is on, and the rest is baked after it turns off.
    /// Red if: the HD check runs only before a book's first sentence (or only once).
    @Test func hdSpeechStartingMidBookStopsTheModelCalls() async {
        let rig = Rig(books: ["a": 12], delay: .milliseconds(15))
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1)])
        await wait({ rig.model.prompts.count >= 2 }, "baking to start")

        rig.pass.isHDSynthesisActive = true
        try? await Task.sleep(for: .milliseconds(80))               // lets an in-flight sentence land
        let settled = rig.model.prompts.count
        try? await Task.sleep(for: .milliseconds(200))
        #expect(rig.model.prompts.count == settled)                 // nothing asked while HD speaks
        #expect(settled < 12)
        #expect(rig.pass.hasPendingWork)

        rig.pass.isHDSynthesisActive = false
        await rig.pass.waitUntilIdle()
        #expect(rig.model.prompts.count == 12)                      // resumed, nothing twice
        #expect(rig.pass.isBaked(rig.ids["a"]!))
    }

    /// OC AC2: a book the reader opened and then closed stays ahead of the others.
    /// given a (1d), b (2d), c (9d) queued / when c is opened then closed / then c is first,
    /// followed by a, b in recency order.
    /// Red if: opening a book no longer stamps its recency (c would fall back to last).
    @Test func closedBookStaysAheadOfOlderBooks() {
        let rig = Rig(books: ["a": 1, "b": 1, "c": 1])
        // Held back so nothing is baked while the order is inspected.
        rig.pass.isHDSynthesisActive = true
        rig.pass.enqueue(entries: [rig.entry("a", daysAgo: 1), rig.entry("b", daysAgo: 2), rig.entry("c", daysAgo: 9)])
        let (a, b, c) = (rig.ids["a"]!, rig.ids["b"]!, rig.ids["c"]!)
        #expect(rig.pass.pendingOrder == [a, b, c])

        rig.pass.activeReadingBookID = c
        rig.pass.activeReadingBookID = nil

        #expect(rig.pass.pendingOrder == [c, a, b])
    }

    /// OC AC3 (relaunch): a FRESH coordinator and store instance, as after a relaunch, resumes
    /// from the sentences the first one persisted and asks only for the rest.
    /// Red if: flush-on-suspend is dropped (the first half never reaches disk) or the second
    /// run re-asks for cached sentences.
    @Test func freshCoordinatorResumesFromDiskAfterSuspend() async {
        let id = UUID()
        let sentences = (0..<8).map { (text: "Hello there, friend relaunch number \($0).", context: ProsodyContext.standalone) }
        let positions = (0..<8).map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) }
        func makePass(_ model: ScriptedModel, _ defaults: UserDefaults) -> ProsodyPassCoordinator {
            ProsodyPassCoordinator(throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
                                   baker: ProsodyBaker(makeSession: model.makeSession), availability: { true },
                                   sentenceSource: { _ in (sentences, positions) })
        }
        let suite = "ProsodyPassQueueGapTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)

        let first = ScriptedModel([.reply(Self.good)], respondDelay: .milliseconds(15))
        let passOne = makePass(first, defaults)
        passOne.enqueue(entries: [.init(id: id, recency: .now)])
        await wait({ first.prompts.count >= 3 }, "first run to bake 3")
        passOne.suspendForExpiry()
        await passOne.waitUntilIdle()
        let doneInFirst = first.prompts.count
        #expect(doneInFirst >= 3 && doneInFirst < 8)
        #expect(!passOne.isBaked(id))

        let second = ScriptedModel([.reply(Self.good)])
        let passTwo = makePass(second, defaults)                     // new coordinator, new ProsodyStore
        passTwo.enqueue(entries: [.init(id: id, recency: .now)])
        await passTwo.waitUntilIdle()

        #expect(second.prompts.count == 8 - doneInFirst)
        #expect(passTwo.isBaked(id))
        try? FileManager.default.removeItem(at: URL.prosodyDirectory.appendingPathComponent("\(id.uuidString)-v\(ProsodyStore.promptVersion).json"))
    }
}

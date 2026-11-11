import Testing
import Foundation
import Observation
@testable import Cadence

/// TASK-013: baking a book must not re-render the library grid. Two CPU-limit kills in the
/// background (each ~91% CPU for 53 s) traced to `BookCoverCell.body` re-evaluating for every
/// book on every baked sentence, each evaluation probing the on-device model live.
@MainActor
struct LibraryCellInvalidationTests {

    /// One library cell: re-arms an observation of exactly what the cell's body reads and counts
    /// how many times that read was invalidated (that is, how many times SwiftUI would have
    /// re-evaluated the body).
    @MainActor private final class Cell {
        private(set) var invalidations = 0
        private let read: @MainActor () -> Void
        init(read: @escaping @MainActor () -> Void) { self.read = read; arm() }
        private func arm() {
            withObservationTracking { read() } onChange: { [weak self] in
                Task { @MainActor in self?.invalidations += 1; self?.arm() }
            }
        }
    }

    private static let good = "<speak>Hello <emphasis level=\"moderate\">there</emphasis>, friend.</speak>"

    private func makePass(bookID: UUID, suite: String, texts: [String]) -> ProsodyPassCoordinator {
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let model = ScriptedModel([.reply(Self.good)], respondDelay: .milliseconds(2))
        return ProsodyPassCoordinator(
            throttle: .zero, defaults: defaults, pollInterval: .milliseconds(5),
            baker: ProsodyBaker(makeSession: model.makeSession),
            availability: { true },
            sentenceSource: { _ in
                let sentences = texts.map { (text: $0, context: ProsodyContext.standalone) }
                let positions = texts.indices.map { ProsodyPassCoordinator.ReadingPosition(chapter: 0, token: $0 * 10) }
                return (sentences, positions)
            })
    }

    /// 40 other books wait in the grid while one bakes 60 sentences. The waiting cells are never
    /// invalidated; the baking cell at most once per baked sentence (before the fix every cell was
    /// invalidated on every sentence: 41 cells x 60 sentences).
    @Test func bakingReRendersOnlyTheBakingBooksCell() async {
        let sentenceCount = 60
        let others = 40
        let bookID = UUID()
        let suite = "LibraryCellInvalidationTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                ProsodyStore.removeCache(bookID: bookID) }
        let texts = (0..<sentenceCount).map { "Hello there, friend number \($0)." }
        let pass = makePass(bookID: bookID, suite: suite, texts: texts)

        // The same read `BookCoverCell.prepLabel` makes.
        let baking = Cell { _ = pass.status(for: bookID).label }
        let waiting = (0..<others).map { _ in
            let id = UUID()
            return Cell { _ = pass.status(for: id).label }
        }

        pass.enqueue(entries: [.init(id: bookID, recency: .now)])
        await pass.waitUntilIdle()
        try? await Task.sleep(for: .milliseconds(50))       // let the last invalidation land

        let waitingTotal = waiting.reduce(0) { $0 + $1.invalidations }
        print("CELL-INVALIDATIONS baking=\(baking.invalidations) waitingTotal=\(waitingTotal) cells=\(others + 1) sentences=\(sentenceCount)")
        #expect(pass.isBaked(bookID))
        #expect(waitingTotal == 0, "a waiting book's cell re-rendered while another book baked")
        #expect(baking.invalidations <= sentenceCount + 2,
                "the baking cell re-rendered more than once per sentence (plus start and finish)")
        #expect(pass.status(for: bookID).label == nil)       // done: the label is gone
    }

    /// The label a cell shows still follows the pass: queued, then a percentage, then nothing; and
    /// the Settings switch hides it.
    @Test func theCellLabelFollowsTheBookThroughQueuedBakingDoneAndOff() async {
        let bookID = UUID()
        let suite = "LibraryCellInvalidationTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
                ProsodyStore.removeCache(bookID: bookID) }
        let texts = (0..<40).map { "Hello there, friend number \($0)." }
        let pass = makePass(bookID: bookID, suite: suite, texts: texts)
        let status = pass.status(for: bookID)
        #expect(status.label == .init(text: "Narration queued", active: false))

        pass.enqueue(entries: [.init(id: bookID, recency: .now)])
        for _ in 0..<400 where status.label?.active != true { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(status.label?.active == true)
        #expect(status.label?.text.hasPrefix("Narration ") == true)

        pass.setPreparationEnabled(false)
        #expect(status.label == nil)
        pass.setPreparationEnabled(true)
        await pass.waitUntilIdle()
        #expect(status.label == nil)
        #expect(pass.isBaked(bookID))
    }

    /// Reading the availability from a body is a cache read: it never probes the model again.
    @Test func readingModelAvailabilityNeverReprobesTheModel() {
        _ = ProsodyBaker.isModelAvailable                  // first read may probe
        let probes = ProsodyBaker.availabilityProbeCount
        for _ in 0..<10_000 { _ = ProsodyBaker.isModelAvailable }
        #expect(ProsodyBaker.availabilityProbeCount == probes)

        ProsodyBaker.refreshModelAvailability()            // the foreground refresh is the one re-probe
        #expect(ProsodyBaker.availabilityProbeCount == probes + 1)
    }
}

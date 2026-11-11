import Testing
import Foundation
import UIKit
@testable import Cadence

// TASK-017: HD is the default engine. These cover the Wi-Fi download gate, the auto-downloader,
// the Apple-to-HD handover, the background compute placement, and the backgrounded stall path.
// The default-resolution matrix is in HDVoiceSettingsTests.

private func freshDefaults() -> (UserDefaults, () -> Void) {
    let name = "cadence.hd.default.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    return (d, { d.removePersistentDomain(forName: name) })
}

// MARK: - The download gate (NAR-8 AC2)

struct HDDownloadGateTests {

    private func decide(enabled: Bool = true, installed: Bool = false, downloading: Bool = false,
                        paused: Bool = false, network: NetworkCondition = .wifi,
                        cellular: Bool = false) -> HDDownloadGate.Decision {
        HDDownloadGate.decide(enabled: enabled, installed: installed, downloading: downloading,
                              paused: paused, network: network, allowsCellular: cellular)
    }

    @Test func startsOnWifiWhenWantedAndMissing() {
        #expect(decide() == .start)
    }

    @Test func idleWhenThereIsNothingToDoOrTheUserStoppedIt() {
        #expect(decide(enabled: false) == .idle)
        #expect(decide(installed: true) == .idle)
        #expect(decide(downloading: true) == .idle)
        #expect(decide(paused: true) == .idle)
        // off wins over a good connection, and over cellular being allowed
        #expect(decide(enabled: false, network: .wifi, cellular: true) == .idle)
    }

    @Test func waitsOnCellularUnlessAllowed() {
        #expect(decide(network: .cellular) == .waiting)
        #expect(decide(network: .cellular, cellular: true) == .start)
    }

    @Test func waitsWhenOfflineEvenIfCellularIsAllowed() {
        #expect(decide(network: .offline) == .waiting)
        #expect(decide(network: .offline, cellular: true) == .waiting)
    }

    @Test func meteredWifiLikeLowDataModeCountsAsCellular() {
        #expect(decide(network: NetworkCondition(isReachable: true, isMetered: true)) == .waiting)
    }
}

// MARK: - The auto-downloader (fake monitor, fake start closure)

@MainActor
private final class FakeMonitor: NetworkConditionMonitoring {
    var condition: NetworkCondition
    var onChange: (() -> Void)?
    private(set) var startCount = 0
    init(_ condition: NetworkCondition) { self.condition = condition }
    func start() { startCount += 1 }
    func change(to next: NetworkCondition) { condition = next; onChange?() }
}

@Suite(.serialized) @MainActor
struct HDVoiceAutoDownloaderTests {

    private struct Rig {
        let downloader: HDVoiceAutoDownloader
        let monitor: FakeMonitor
        let settings: HDVoiceSettings
        let store: HDVoiceModelStore
        let defaults: UserDefaults
        let cleanup: () -> Void
        let starts: Counter
    }

    @MainActor final class Counter { var n = 0 }

    private func rig(_ network: NetworkCondition) -> Rig {
        let (d, cleanup) = freshDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hd-auto-\(UUID().uuidString)")
        let store = HDVoiceModelStore(rootDirectory: root)
        let settings = HDVoiceSettings(defaults: d)
        let monitor = FakeMonitor(network)
        let counter = Counter()
        let downloader = HDVoiceAutoDownloader(store: store, settings: settings, monitor: monitor,
                                               startDownload: { counter.n += 1 })
        return Rig(downloader: downloader, monitor: monitor, settings: settings, store: store,
                   defaults: d, cleanup: cleanup, starts: counter)
    }

    @Test func isInertUntilStarted() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.evaluate()
        #expect(r.starts.n == 0)
        #expect(r.monitor.startCount == 0)
    }

    @Test func freshInstallOnWifiStartsTheDownload() {
        let r = rig(.wifi); defer { r.cleanup() }
        #expect(r.defaults.object(forKey: HDVoiceSettings.enabledKey) == nil)   // the switch was never touched
        r.downloader.start()
        #expect(r.starts.n == 1)
        #expect(r.monitor.startCount == 1)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func startingTwiceStartsTheMonitorOnce() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        r.downloader.start()
        #expect(r.monitor.startCount == 1)
    }

    @Test func cellularWaitsThenStartsWhenWifiReturns() {
        let r = rig(.cellular); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.starts.n == 0)
        #expect(r.downloader.isWaitingForNetwork)
        r.monitor.change(to: .wifi)
        #expect(r.starts.n == 1)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func cellularStartsWhenTheUserAllowedIt() {
        let r = rig(.cellular); defer { r.cleanup() }
        r.settings.allowsCellularDownload = true
        r.downloader.start()
        #expect(r.starts.n == 1)
    }

    @Test func offlineWaitsEvenWithCellularAllowed() {
        let r = rig(.offline); defer { r.cleanup() }
        r.settings.allowsCellularDownload = true
        r.downloader.start()
        #expect(r.starts.n == 0)
        #expect(r.downloader.isWaitingForNetwork)
    }

    @Test func explicitOffNeverDownloads() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.settings.isEnabled = false
        r.downloader.start()
        r.monitor.change(to: .cellular)
        r.monitor.change(to: .wifi)
        #expect(r.starts.n == 0)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func turningHDOnLaterStartsItOnTheNextEvaluation() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.settings.isEnabled = false
        r.downloader.start()
        #expect(r.starts.n == 0)
        r.settings.isEnabled = true
        r.downloader.evaluate()
        #expect(r.starts.n == 1)
    }

    @Test func cancellingPausesUntilHDIsTurnedOnAgain() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.starts.n == 1)
        r.downloader.userCancelledDownload()
        #expect(r.settings.isAutoDownloadPaused)
        r.monitor.change(to: .cellular)
        r.monitor.change(to: .wifi)
        #expect(r.starts.n == 1)                       // not refetched by itself
        r.settings.isEnabled = true                    // the user turns HD on again
        r.downloader.evaluate()
        #expect(r.starts.n == 2)
    }

    @Test func alreadyInstalledNeverStartsAgain() throws {
        let r = rig(.wifi); defer { r.cleanup() }
        try HDReadingSessionTests.Env.writeFakeModels(into: r.store.rootDirectory)
        defer { try? FileManager.default.removeItem(at: r.store.rootDirectory) }
        r.store.refresh()
        #expect(r.store.isInstalled)
        r.downloader.start()
        #expect(r.starts.n == 0)
    }
}

// MARK: - A running download follows the network (Wi-Fi drops to cellular, or goes away)

/// A model store whose download runs until something stops it, with no network.
@MainActor
private final class FakeStore: HDModelDownloading {
    var isInstalled = false
    var isDownloading = false
    private(set) var starts = 0
    private(set) var pauses = 0
    private(set) var cancels = 0
    func startDownload() { starts += 1; isDownloading = true }
    func cancelDownload() { cancels += 1; isDownloading = false }
    func pauseDownload() async {
        pauses += 1
        await Task.yield()                  // a real pause takes time to wind down
        isDownloading = false
    }
}

@Suite(.serialized) @MainActor
struct HDDownloadFollowsTheNetworkTests {

    private struct Rig {
        let downloader: HDVoiceAutoDownloader
        let monitor: FakeMonitor
        let settings: HDVoiceSettings
        let store: FakeStore
        let cleanup: () -> Void
    }

    private func rig(_ network: NetworkCondition = .wifi, cellularAllowed: Bool = false) -> Rig {
        let (d, cleanup) = freshDefaults()
        let settings = HDVoiceSettings(defaults: d)
        settings.allowsCellularDownload = cellularAllowed
        let store = FakeStore()
        let monitor = FakeMonitor(network)
        let downloader = HDVoiceAutoDownloader(store: store, settings: settings, monitor: monitor)
        downloader.start()
        return Rig(downloader: downloader, monitor: monitor, settings: settings, store: store, cleanup: cleanup)
    }

    @Test func wifiDroppingToCellularPausesTheDownloadAndWifiReturningResumesIt() async {
        let r = rig(); defer { r.cleanup() }
        #expect(r.store.starts == 1)
        #expect(r.store.isDownloading)

        r.monitor.change(to: .cellular)
        await waitUntil { !r.store.isDownloading }
        #expect(r.store.pauses == 1)
        #expect(r.store.starts == 1)                      // not restarted on cellular
        #expect(r.downloader.isWaitingForNetwork)
        #expect(r.settings.isAutoDownloadPaused == false) // a network pause is not the user's cancel

        r.monitor.change(to: .wifi)
        #expect(r.store.starts == 2)                      // resumed
        #expect(r.store.isDownloading)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func goingOfflinePausesAndTheNextWifiResumes() async {
        let r = rig(); defer { r.cleanup() }
        r.monitor.change(to: .offline)
        await waitUntil { !r.store.isDownloading }
        #expect(r.store.pauses == 1)
        #expect(r.downloader.isWaitingForNetwork)
        r.monitor.change(to: .wifi)
        #expect(r.store.starts == 2)
    }

    @Test func aDownloadTheUserStartedIsNotPausedByTheNetwork() async {
        let r = rig(.cellular); defer { r.cleanup() }
        #expect(r.store.starts == 0)                      // waiting: cellular not allowed
        r.downloader.userStartedDownload()                // the user tapped Download
        #expect(r.store.starts == 1)
        r.monitor.change(to: .offline)
        r.monitor.change(to: .cellular)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.store.pauses == 0)
        #expect(r.store.isDownloading)
    }

    @Test func allowingCellularMeansTheDownloadKeepsGoingOnCellular() async {
        let r = rig(cellularAllowed: true); defer { r.cleanup() }
        r.monitor.change(to: .cellular)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.store.pauses == 0)
        #expect(r.store.isDownloading)
        r.monitor.change(to: .offline)                    // but no connection at all still pauses
        await waitUntil { !r.store.isDownloading }
        #expect(r.store.pauses == 1)
    }

    /// Wi-Fi comes back while the pause is still winding down: the resume must wait for it, then happen once.
    @Test func wifiReturningBeforeThePauseFinishesResumesExactlyOnce() async {
        let r = rig(); defer { r.cleanup() }
        r.monitor.change(to: .cellular)
        r.monitor.change(to: .wifi)
        r.monitor.change(to: .cellular)
        r.monitor.change(to: .wifi)
        await waitUntil { r.store.starts >= 2 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.store.pauses == 1)
        #expect(r.store.starts == 2)
        #expect(r.store.isDownloading)
    }

    @Test func wifiStaysWifiNeverPauses() async {
        let r = rig(); defer { r.cleanup() }
        r.monitor.change(to: .wifi)
        r.downloader.evaluate()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(r.store.pauses == 0)
        #expect(r.store.starts == 1)
    }

    @Test func turningHDOffStopsTheRunningDownloadAndTurningItOnStartsIt() {
        let r = rig(); defer { r.cleanup() }
        r.downloader.setHDEnabled(false)
        #expect(r.settings.isEnabled == false)
        #expect(r.store.cancels == 1)
        #expect(r.store.isDownloading == false)
        r.downloader.setHDEnabled(true)
        #expect(r.settings.isEnabled)
        #expect(r.store.starts == 2)
    }
}

// MARK: - One HD switch (NAR-8 AC7)

@Suite(.serialized) @MainActor
struct HDSingleSwitchTests {

    /// A `preferHDVoice` stored by an earlier build must not turn HD off.
    @Test func aStoredPreferHDVoiceIsIgnored() throws {
        UserDefaults.standard.set(false, forKey: "preferHDVoice")
        defer { UserDefaults.standard.removeObject(forKey: "preferHDVoice") }
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil)
        #expect(env.session.hdVoiceEnabled)
        #expect(env.settings.isEnabled)
        #expect(UserDefaults.standard.object(forKey: HDVoiceSettings.enabledKey) == nil)   // default untouched
    }

    /// The library toggle and the reader's toggle write the same key, so either one is seen by the other.
    @Test func theLibraryToggleAndTheReaderToggleDriveTheSameSwitch() throws {
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil)
        HDVoiceAutoDownloader.shared.setHDEnabled(false)                       // what the library toggle calls
        #expect(UserDefaults.standard.object(forKey: HDVoiceSettings.enabledKey) as? Bool == false)
        #expect(HDVoiceSettings().isEnabled == false)
        env.session.setHDVoiceEnabled(true)                                    // what the reader toggle calls
        #expect(UserDefaults.standard.object(forKey: HDVoiceSettings.enabledKey) as? Bool == true)
        #expect(env.session.hdVoiceEnabled)
        #expect(HDVoiceSettings().isEnabled)
    }
}

// MARK: - The failure message has one home

struct HDFailureMessageTests {
    @Test func theDownloadFailedLeadInIsWrittenOnce() {
        let state = HDVoiceModelStore.State.failed("The Internet connection appears to be offline.")
        let message = state.failureMessage
        #expect(message == "Download failed: The Internet connection appears to be offline.")
        #expect(message?.components(separatedBy: "Download failed:").count == 2)
        #expect(HDVoiceModelStore.State.installed.failureMessage == nil)
        #expect(HDVoiceModelStore.State.notInstalled.failureMessage == nil)
    }
}

// MARK: - Compute placement (background GPU refusal)

/// Records every placement it is told, and produces valid audio so the engine runs normally.
private final class PlacementSynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _placements: [HDComputePlacement] = []
    var placements: [HDComputePlacement] { lock.withLock { _placements } }
    private var _texts: [String] = []
    /// Every text the engine asked to have synthesized, in order.
    var texts: [String] { lock.withLock { _texts } }
    func prepare() async throws {}
    func synthesize(text: String, voice: String) async throws -> [Float] {
        lock.withLock { _texts.append(text) }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }
    func shutdown() async {}
    func setPlacement(_ placement: HDComputePlacement) { lock.withLock { _placements.append(placement) } }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
}

@Suite(.serialized) @MainActor
struct HDComputePlacementTests {

    @Test func foregroundIsGPUAndBackgroundIsCPU() {
        #expect(HDComputePlacement.forApp(inBackground: false) == .gpu)
        #expect(HDComputePlacement.forApp(inBackground: true) == .cpuOnly)
    }

    @Test func aGPUSynthesisCaughtByTheBackgroundIsRedoneOnCPUExactlyOnce() {
        typealias P = HDComputePlacement
        #expect(P.shouldRedoOnCPU(ranOn: .gpu, wanted: .cpuOnly, attempt: 1))
        #expect(!P.shouldRedoOnCPU(ranOn: .gpu, wanted: .cpuOnly, attempt: 2))   // no loop
        #expect(!P.shouldRedoOnCPU(ranOn: .gpu, wanted: .gpu, attempt: 1))       // foreground: a failure is real
        #expect(!P.shouldRedoOnCPU(ranOn: .cpuOnly, wanted: .cpuOnly, attempt: 1))
        #expect(!P.shouldRedoOnCPU(ranOn: .cpuOnly, wanted: .gpu, attempt: 1))
    }

    @Test func engineStartedInTheForegroundUsesTheGPU() {
        let synth = PlacementSynth()
        _ = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: InterruptionOutput(),
                               notificationCenter: NotificationCenter(), isInBackground: { false })
        #expect(synth.placements == [.gpu])
    }

    @Test func engineCreatedWhileBackgroundedStartsOnTheCPU() {
        let synth = PlacementSynth()
        _ = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: InterruptionOutput(),
                               notificationCenter: NotificationCenter(), isInBackground: { true })
        #expect(synth.placements == [.cpuOnly])
    }

    @Test func leavingAndReturningMovesTheModelsToCPUAndBack() async {
        let synth = PlacementSynth()
        let center = NotificationCenter()
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: InterruptionOutput(),
                                        notificationCenter: center, isInBackground: { false })
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await waitUntil { synth.placements.count >= 2 }
        #expect(synth.placements == [.gpu, .cpuOnly])
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitUntil { synth.placements.count >= 3 }
        #expect(synth.placements == [.gpu, .cpuOnly, .gpu])
        withExtendedLifetime(engine) {}
    }

    @Test func aReleasedEngineStopsObserving() async {
        let synth = PlacementSynth()
        let center = NotificationCenter()
        var engine: PocketSpeechEngine? = PocketSpeechEngine(
            synthesizer: synth, aligner: nil, output: InterruptionOutput(),
            notificationCenter: center, isInBackground: { false })
        engine = nil
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(synth.placements == [.gpu])
        _ = engine
    }
}

// MARK: - Handover and the backgrounded fallback (session level, stub engine)

@Suite(.serialized) @MainActor
struct HDHandoverTests {

    private func quietConfig(stall: TimeInterval = 60) -> PocketSpeechEngine.Configuration {
        var c = PocketSpeechEngine.Configuration()
        c.tick = .milliseconds(5)
        c.backPressurePoll = .milliseconds(10)
        c.stallLimit = stall
        return c
    }

    @Test func theDefaultStallLimitIsEightSeconds() {
        #expect(PocketSpeechEngine.Configuration().stallLimit == 8)
    }

    // NAR-8 AC3: Apple narrates until the model lands, then HD takes over at a sentence boundary.
    @Test func appleCoversUntilInstalledThenHandsOverAtASentenceBoundary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hd-handover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        let synth = PlacementSynth()
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil, hdStore: store, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: synth, aligner: nil, output: InterruptionOutput(),
                               configuration: self.quietConfig(), notificationCenter: NotificationCenter(),
                               isInBackground: { false })
        })
        try await env.loadAndPickBigChapter()
        #expect(env.session.hdVoiceEnabled)                         // never touched: on
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)         // not installed: Apple covers
        #expect(synth.placements.isEmpty)                           // HD engine not even built

        // a boundary before the model has arrived changes nothing
        env.session.appleEngine.onSentenceFinished?(12)
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(synth.placements.isEmpty)

        // the model arrives; the next boundary starts HD loading in the background, Apple keeps talking
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        store.refresh()
        #expect(store.isInstalled)
        env.session.appleEngine.onSentenceFinished?(12)
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(env.session.isPlaying)

        // once HD is warm, the following boundary hands over at exactly that sentence. The simulator's
        // real Apple engine is speaking too and reports its own sentence boundaries, so a real one can
        // win the race against the 12 injected here. Record which boundary the handover actually
        // happened at (the first one delivered after which the session left Apple) and assert on that.
        let realBoundary = env.session.appleEngine.onSentenceFinished
        var handoverToken: Int?
        env.session.appleEngine.onSentenceFinished = { next in
            realBoundary?(next)
            if handoverToken == nil, env.session.playbackPhase != .synthesizing { handoverToken = next }
        }
        for _ in 0..<500 where env.session.playbackPhase == .synthesizing {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(env.session.playbackPhase != .synthesizing)
        #expect(env.session.isPlaying)
        #expect(env.session.hdNotice == nil)
        // HD starts speaking at the word where Apple's sentence ended, not from the top or the old spot
        await waitUntil { !synth.texts.isEmpty }
        let words = try #require(env.session.documentChapters?[env.session.chapterIndex].words)
        let first = try #require(synth.texts.first)
        let at = try #require(handoverToken, "the handover never went through a sentence boundary")
        // The first thing HD says begins with the word where the sentence boundary was. `contains` would
        // also pass for a start earlier in the chapter whenever that word appears later in the chunk,
        // so pin the start.
        #expect(first.hasPrefix(words[at].text), "HD began with \"\(first.prefix(40))\", not word \(at) \"\(words[at].text)\"")
        // and the highlight is on that word, not before it (never rewound) and not past it (nothing has played yet)
        #expect(env.session.highlightedTokenIndex == at)
        await env.tearDown()
    }

    // The chapter-boundary half of the handover: the next play() picks HD once it is warm.
    @Test func handsOverAtTheNextChapterStart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hd-handover-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: true, hdStore: store, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: PlacementSynth(), aligner: nil, output: InterruptionOutput(),
                               configuration: self.quietConfig(), notificationCenter: NotificationCenter(),
                               isInBackground: { false })
        })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        store.refresh()

        let chapter = env.session.chapterIndex
        var handedOver = false
        for _ in 0..<500 {
            env.session.goToChapter(chapter)              // each chapter start asks selectEngine again
            if env.session.playbackPhase != .synthesizing { handedOver = true; break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(handedOver)
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // NAR-8 AC5 + AC6: backgrounded HD that stops producing played audio falls back to Apple and keeps playing.
    @Test func aStalledBackgroundedHDFallsBackToAppleAndKeepsPlaying() async throws {
        let synth = PlacementSynth()
        // InterruptionOutput never advances playedFrames: the stall detector must fire.
        let env = try HDReadingSessionTests.Env(installModels: true, enabled: nil, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: synth, aligner: nil, output: InterruptionOutput(),
                               configuration: self.quietConfig(stall: 0.5), notificationCenter: NotificationCenter(),
                               isInBackground: { true })
        })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase != .synthesizing)         // HD chosen, installed, default on
        #expect(synth.placements == [.cpuOnly])                     // and told to compute on the CPU

        await waitUntil(timeout: .seconds(30)) { env.session.hdNotice != nil }
        let notice = try #require(env.session.hdNotice, "the stall was never reported")
        #expect(notice.contains("stalled"))
        #expect(env.session.playbackPhase == .synthesizing)         // Apple carries on
        #expect(env.session.isPlaying)
        #expect(env.session.highlightedTokenIndex >= 7)             // from the same word, never rewound
        await env.tearDown()
    }

    // The default matrix at session level: unset with models installed uses HD.
    @Test func unsetSwitchWithModelsInstalledUsesHD() async throws {
        let env = try HDReadingSessionTests.Env(installModels: true, enabled: nil, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: PlacementSynth(), aligner: nil, output: InterruptionOutput(),
                               configuration: self.quietConfig(), notificationCenter: NotificationCenter(),
                               isInBackground: { false })
        })
        try await env.loadAndPickBigChapter()
        #expect(env.session.hdVoiceEnabled)
        env.session.play()
        #expect(env.session.playbackPhase != .synthesizing)
        await env.tearDown()
    }
}

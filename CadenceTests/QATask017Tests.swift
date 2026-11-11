import Testing
import Foundation
import UIKit
import SwiftData
@testable import Cadence

// QA (Worf) tests for TASK-017, NAR-8 "Default voice". Written blind: nothing here reuses the
// implementer's stubs, only the session rig (HDReadingSessionTests.Env), which owns the host
// defaults/fake-model save-and-restore. Each test names the code change that turns it red.
// Round 2 (after 42b6d97): every defect round 1 found is fixed, so the old `withKnownIssue` wrappers
// are plain assertions now, and the crash-sentinel and Wi-Fi suites at the bottom are new.

// MARK: - Helpers (private so they cannot drift from the implementer's)

private func qaDefaults() -> (UserDefaults, () -> Void) {
    let name = "cadence.qa017.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    return (d, { d.removePersistentDomain(forName: name) })
}

@MainActor
private func qaWait(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
}

/// Records every call. `delayAfterFirstCall` makes every synthesis after the first slow, which
/// models CPU-only synthesis that cannot keep up with playback.
private final class QASynth: PocketSynthesizing, @unchecked Sendable {
    let sampleRate = 24_000.0
    private let lock = NSLock()
    private var _texts: [String] = []
    private var _placements: [HDComputePlacement] = []
    private var _placementAtCall: [HDComputePlacement] = []
    private var _current: HDComputePlacement?
    var delayFirstCall: TimeInterval = 0
    var delayAfterFirstCall: TimeInterval = 0

    var texts: [String] { lock.withLock { _texts } }
    var placements: [HDComputePlacement] { lock.withLock { _placements } }
    /// The placement the synthesizer was set to at the moment each synthesis began.
    var placementAtCall: [HDComputePlacement] { lock.withLock { _placementAtCall } }

    func prepare() async throws {}

    func synthesize(text: String, voice: String) async throws -> [Float] {
        let index: Int = lock.withLock {
            _texts.append(text)
            if let c = _current { _placementAtCall.append(c) }
            return _texts.count
        }
        let delay = index == 1 ? delayFirstCall : delayAfterFirstCall
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        let words = max(1, text.split(whereSeparator: \.isWhitespace).count)
        let n = Int(0.3 * Double(words) * sampleRate)
        return (0..<n).map { i in i == 0 ? 0.5 : Float(sin(Double(i) * 0.05)) * 0.5 }
    }

    func shutdown() async {}
    func setPlacement(_ placement: HDComputePlacement) {
        lock.withLock { _placements.append(placement); _current = placement }
    }
}

/// Plays everything queued instantly, so the engine is only ever waiting on the synthesizer.
@MainActor
private final class QAInstantOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    private var enqueued = 0
    var playedFrames: Int { enqueued }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) { enqueued += samples.count }
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() { enqueued = 0 }
    func deactivateAudioSession() {}
}

/// Never plays anything: the session sees HD as chosen and then frozen, so the highlight stays
/// exactly where the handover put it.
@MainActor
private final class QAFrozenOutput: HDAudioOutput {
    var onError: ((String) -> Void)?
    var playedFrames: Int { 0 }
    func prepare(sampleRate: Double) throws {}
    func enqueue(_ samples: [Float]) {}
    func setPlaybackRate(_ rate: Double) {}
    func pause() {}
    func resume() {}
    func stop() {}
    func deactivateAudioSession() {}
}

@MainActor
private final class QANetwork: NetworkConditionMonitoring {
    var condition: NetworkCondition
    var onChange: (() -> Void)?
    init(_ c: NetworkCondition) { condition = c }
    func start() {}
    func change(to next: NetworkCondition) { condition = next; onChange?() }
}

@MainActor
private final class QABox<T> { var value: T?; init(_ v: T? = nil) { value = v } }

private func qaTempRoot(_ tag: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("qa017-\(tag)-\(UUID().uuidString)")
}

// MARK: - NAR-8 AC1: the default and the sentinel, against a fresh instance every time

struct QAHDDefaultSettingsTests {

    // OC: NAR-8 AC1. Red if the `?? true` in resolvedEnabled flips to false (unset would read OFF).
    @Test func neverTouchedReadsOnAndWritesNothing() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        #expect(s.isEnabled == true)
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) == nil)   // reading must not persist a value
    }

    // OC: NAR-8 AC1 "a user who turned it off keeps it off". Red if the getter ignored a stored false.
    @Test func explicitOffSurvivesAFreshInstanceAndExplicitOnToo() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        HDVoiceSettings(defaults: d).isEnabled = false
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        HDVoiceSettings(defaults: d).isEnabled = true
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)
    }

    // OC: NAR-8 AC1 "stays off until the user turns it on", the user never touched the switch.
    // Red if the sentinel stops writing an explicit false (the ON default would win next launch),
    // or stops recording the reason.
    @Test func crashWithSwitchNeverTouchedTurnsHDOffAndItStaysOffAcrossLaunches() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let dying = HDVoiceSettings(defaults: d)
        dying.beginAttempt()                                  // process dies here
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) == nil)

        let launch1 = HDVoiceSettings(defaults: d)            // fresh instance = next launch
        #expect(launch1.recoverFromCrashIfNeeded() == true)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        #expect(HDVoiceSettings(defaults: d).attemptDepth == 0)
        #expect(HDVoiceSettings(defaults: d).autoDisabledReason?.contains("quit unexpectedly") == true)

        // launch after that: nothing in flight, and it must not flip back to the default ON
        let launch2 = HDVoiceSettings(defaults: d)
        #expect(launch2.recoverFromCrashIfNeeded() == false)
        #expect(launch2.isEnabled == false)
    }

    // OC: NAR-8 AC1 "until the user turns it on". Red if turning it on left the stale reason, or
    // did not persist the true.
    @Test func userTurningItBackOnClearsTheReasonAndStaysOn() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        s.beginAttempt()
        HDVoiceSettings(defaults: d).recoverFromCrashIfNeeded()
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        HDVoiceSettings(defaults: d).isEnabled = true
        let fresh = HDVoiceSettings(defaults: d)
        #expect(fresh.isEnabled == true)
        #expect(fresh.autoDisabledReason == nil)
        #expect(fresh.recoverFromCrashIfNeeded() == false)
    }

    // Boundary: 0 attempts (no crash), 1, 2 nested, and an unbalanced extra end.
    // Red if endAttempt stopped decrementing, or if it could go below zero.
    @Test func attemptDepthBoundaries() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let s = HDVoiceSettings(defaults: d)
        #expect(s.attemptDepth == 0)
        s.beginAttempt(); s.beginAttempt()
        #expect(s.attemptDepth == 2)
        s.endAttempt()
        #expect(s.attemptDepth == 1)                          // still inside one bracket: a death now is a crash
        s.endAttempt(); s.endAttempt()                        // one more end than begins
        #expect(s.attemptDepth == 0)
        #expect(s.recoverFromCrashIfNeeded() == false)
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) == nil)
    }

    // Negative: a stale counter with the switch already explicitly off must not invent a message.
    @Test func staleCounterWithSwitchOffWritesNoReason() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        HDVoiceSettings(defaults: d).isEnabled = false
        HDVoiceSettings(defaults: d).beginAttempt()
        let s = HDVoiceSettings(defaults: d)
        #expect(s.recoverFromCrashIfNeeded() == true)
        #expect(s.autoDisabledReason == nil)
        #expect(s.isEnabled == false)
        #expect(s.attemptDepth == 0)
    }
}

// MARK: - NAR-8 AC4 and AC2: the downloader decisions that guard against re-downloading

@Suite(.serialized) @MainActor
struct QAHDDownloaderTests {

    private struct Rig {
        let downloader: HDVoiceAutoDownloader
        let monitor: QANetwork
        let settings: HDVoiceSettings
        let defaults: UserDefaults
        let cleanup: () -> Void
        let starts: QABox<Int>
    }

    private func rig(_ net: NetworkCondition) -> Rig {
        let (d, cleanup) = qaDefaults()
        let store = HDVoiceModelStore(rootDirectory: qaTempRoot("dl"))
        let settings = HDVoiceSettings(defaults: d)
        let monitor = QANetwork(net)
        let starts = QABox<Int>(0)
        let dl = HDVoiceAutoDownloader(store: store, settings: settings, monitor: monitor,
                                       startDownload: { starts.value = (starts.value ?? 0) + 1 })
        return Rig(downloader: dl, monitor: monitor, settings: settings, defaults: d, cleanup: cleanup, starts: starts)
    }

    // OC: NAR-8 AC4 (cancel). Red if userCancelledDownload stops persisting the pause: every Wi-Fi
    // flip would then restart a download the user cancelled. Persistence read through a FRESH instance.
    @Test func cancelledDownloadIsNotRestartedByNetworkChangesEvenAfterARelaunch() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.starts.value == 1)
        r.downloader.userCancelledDownload()
        #expect(HDVoiceSettings(defaults: r.defaults).isAutoDownloadPaused == true)
        for n in [NetworkCondition.offline, .cellular, .wifi, .offline, .wifi] { r.monitor.change(to: n) }
        r.downloader.evaluate()
        #expect(r.starts.value == 1)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    // OC: NAR-8 AC4 "until they turn HD on again". Red if isEnabled=true stopped clearing the pause.
    @Test func turningHDOnClearsThePauseAndTheNextEvaluationStartsExactlyOnce() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.settings.isAutoDownloadPaused = true
        r.downloader.start()
        #expect(r.starts.value == 0)
        HDVoiceSettings(defaults: r.defaults).isEnabled = true
        #expect(HDVoiceSettings(defaults: r.defaults).isAutoDownloadPaused == false)
        r.downloader.evaluate()
        #expect(r.starts.value == 1)
    }

    // OC: NAR-8 AC2 "starts when Wi-Fi returns", plus the reader-settings cellular toggle.
    // Red if allowsCellularDownload were ignored by evaluate(): the toggle's onChange would do nothing.
    @Test func allowingCellularWhileWaitingStartsOnTheNextEvaluate() {
        let r = rig(.cellular); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.starts.value == 0)
        #expect(r.downloader.isWaitingForNetwork)
        r.settings.allowsCellularDownload = true
        r.downloader.evaluate()
        #expect(r.starts.value == 1)
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    // Boundary: offline then Wi-Fi, once. Red if offline were treated as startable.
    @Test func offlineThenWifiStartsExactlyOnceAndOnlyOnWifi() {
        let r = rig(.offline); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.starts.value == 0)
        #expect(r.downloader.isWaitingForNetwork)
        r.monitor.change(to: .wifi)
        #expect(r.starts.value == 1)
        #expect(r.downloader.isWaitingForNetwork == false)
    }
}

// MARK: - Backgrounding: placement order and in-flight behavior at engine level

@Suite(.serialized) @MainActor
struct QAHDPlacementTests {

    // OC: AC6 + races on fast bg/fg flips. Red if the observers hop through unordered Tasks, or
    // the two transitions are swapped: the synthesizer must end on the placement of the LAST event.
    @Test func rapidFlipsReachTheSynthesizerInOrderAndEndOnTheLastEvent() async {
        let synth = QASynth()
        let center = NotificationCenter()
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: QAInstantOutput(),
                                        notificationCenter: center, isInBackground: { false })
        let events: [Notification.Name] = [
            UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
            UIApplication.didEnterBackgroundNotification, UIApplication.willEnterForegroundNotification,
            UIApplication.didEnterBackgroundNotification,
        ]
        for e in events { center.post(name: e, object: nil) }
        await qaWait { synth.placements.count >= 6 }
        #expect(synth.placements == [.gpu, .cpuOnly, .gpu, .cpuOnly, .gpu, .cpuOnly])
        withExtendedLifetime(engine) {}
    }

    // OC: AC6 "a switch while a synthesis is queued" and AC3 "no lost or doubled words".
    // Backgrounding while sentence 1 is in flight: that one keeps its start placement (the real
    // synthesizer redoes it, FluidPocketSynthesizer.synthesize), every later sentence starts on the
    // CPU, and all three sentences are spoken once, in order. Red if the engine dropped or repeated
    // a sentence around the swap, or stopped telling the synthesizer.
    @Test func backgroundedWhileASynthesisIsInFlightKeepsEverySentenceOnceAndMovesLaterOnesToCPU() async throws {
        let synth = QASynth()
        synth.delayFirstCall = 0.4
        let center = NotificationCenter()
        let out = QAInstantOutput()
        var cfg = PocketSpeechEngine.Configuration()
        cfg.tick = .milliseconds(5); cfg.backPressurePoll = .milliseconds(10); cfg.stallLimit = 30
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: out, configuration: cfg,
                                        notificationCenter: center, isInBackground: { false })
        var finished = 0
        var failures: [String] = []
        engine.onFinishChapter = { finished += 1 }
        engine.onFailure = { failures.append($0) }
        let text = "First sentence here. Second sentence follows. Third one ends."
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        await qaWait { synth.texts.count >= 1 }
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)   // mid-sentence-1
        await qaWait(timeout: .seconds(10)) { finished == 1 || !failures.isEmpty }

        #expect(failures.isEmpty)
        #expect(finished == 1)
        #expect(synth.texts.map { $0.trimmingCharacters(in: .whitespaces) }
                == ["First sentence here.", "Second sentence follows.", "Third one ends."])
        #expect(synth.placementAtCall == [.gpu, .cpuOnly, .cpuOnly])
        #expect(synth.placements == [.gpu, .cpuOnly])
        engine.stop()
    }

    // OC: NAR-8 AC5 "a stall of about 8 seconds" / AC6 "if that cannot keep up, AC5 applies".
    // CPU synthesis that cannot keep up leaves the listener in silence: everything queued has
    // played and the producer has not delivered. stallLimit is 0.4 s and sentence 2 takes 3 s: the
    // engine must report exactly one stall well before sentence 2 returns (the 30 s synthTimeout is
    // not the bound). Red if the starved branch in PocketSpeechEngine.display stops failing at
    // stallLimit (e.g. the `fail(...)` for `starved` is removed or the limit compared is synthTimeout).
    @Test func producerStarvationIsTreatedAsAStallAtTheStallLimit() async {
        let synth = QASynth()
        synth.delayAfterFirstCall = 3
        var cfg = PocketSpeechEngine.Configuration()
        cfg.tick = .milliseconds(5); cfg.backPressurePoll = .milliseconds(10); cfg.stallLimit = 0.4
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: QAInstantOutput(),
                                        configuration: cfg, notificationCenter: NotificationCenter(),
                                        isInBackground: { true })
        var failures: [String] = []
        engine.onFailure = { failures.append($0) }
        let text = "First sentence here. Second sentence follows."
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        await qaWait(timeout: .seconds(1.8)) { !failures.isEmpty }
        #expect(failures.count == 1)
        #expect(failures.first == "HD Voice: synthesis could not keep up.")
        engine.stop()
    }

    // Boundary (just under): sentence 2 takes 0.15 s against a 0.6 s limit, so the gap is shorter
    // than the limit and the chapter must finish with NO failure. Red if starvation failed
    // immediately (limit ignored) instead of after stallLimit.
    @Test func aGapShorterThanTheStallLimitIsNotAStall() async {
        let synth = QASynth()
        synth.delayAfterFirstCall = 0.15
        var cfg = PocketSpeechEngine.Configuration()
        cfg.tick = .milliseconds(5); cfg.backPressurePoll = .milliseconds(10); cfg.stallLimit = 0.6
        let engine = PocketSpeechEngine(synthesizer: synth, aligner: nil, output: QAInstantOutput(),
                                        configuration: cfg, notificationCenter: NotificationCenter(),
                                        isInBackground: { true })
        var failures: [String] = []
        var finished = 0
        engine.onFailure = { failures.append($0) }
        engine.onFinishChapter = { finished += 1 }
        let text = "First sentence here. Second sentence follows."
        engine.speak(text: text, tokens: Tokenizer.tokenize(text), from: 0, rate: 1.0, gender: .female)
        await qaWait(timeout: .seconds(4)) { finished == 1 || !failures.isEmpty }
        #expect(failures.isEmpty)
        #expect(finished == 1)
        #expect(synth.texts.count == 2)
        engine.stop()
    }
}

// MARK: - Session level: handover exactness, negatives, switch and delete

@Suite(.serialized) @MainActor
struct QAHDSessionTests {

    private func quiet() -> PocketSpeechEngine.Configuration {
        var c = PocketSpeechEngine.Configuration()
        c.tick = .milliseconds(5); c.backPressurePoll = .milliseconds(10); c.stallLimit = 60
        return c
    }

    private func frozenEngine(_ synth: QASynth, background: Bool = false) -> PocketSpeechEngine {
        PocketSpeechEngine(synthesizer: synth, aligner: nil, output: QAFrozenOutput(), configuration: quiet(),
                           notificationCenter: NotificationCenter(), isInBackground: { background })
    }

    // OC: AC3 "no lost or doubled words, no highlight jump". At the handover boundary Apple has
    // finished the sentence before token 12; HD must start AT token 12 (not 7 where the reader
    // began, not 0), the highlight must sit on 12, and Apple must no longer be speaking.
    // Red if handleAppleSentenceBoundary stops setting highlightedTokenIndex = nextToken (HD would
    // restart at the old spot and repeat words), or forgets to stop Apple (overlap).
    @Test func handoverStartsHDExactlyAtTheBoundaryTokenAndSilencesApple() async throws {
        let root = qaTempRoot("handover")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        let synth = QASynth()
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil, hdStore: store,
                                                hdEngineFactory: { _ in self.frozenEngine(synth) })
        try await env.loadAndPickBigChapter()
        let words = try #require(env.session.documentChapters?[env.session.chapterIndex].words)
        try #require(words.count > 12)
        let w12 = words[12].text
        try #require(w12 != words[7].text && w12 != words[0].text, "chapter words make the boundary ambiguous")

        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)       // Apple covers: nothing installed
        // Determinism: the simulator's real Apple engine keeps speaking and would report its own
        // words and sentence boundaries, racing the one injected below. Cut every real signal except
        // a boundary at token 12, so the ONLY inputs the session sees are the ones this test drives.
        let sessionBoundary = env.session.appleEngine.onSentenceFinished
        env.session.appleEngine.onWord = nil
        env.session.appleEngine.onSentenceFinished = { next in if next == 12 { sessionBoundary?(next) } }
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        store.refresh()
        // Loop on what proves HD took over (it synthesized), never on playbackPhase: the real Apple
        // engine's "audio began" moves the phase to .playing without any handover.
        for _ in 0..<500 where synth.texts.isEmpty {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        await qaWait { !synth.texts.isEmpty }
        let first = try #require(synth.texts.first)
        #expect(env.session.playbackPhase != .synthesizing)
        #expect(first.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces)).hasPrefix(w12))
        #expect(env.session.highlightedTokenIndex == 12)
        #expect(env.session.appleEngine.isSpeaking == false)
        #expect(env.session.hdNotice == nil)
        await env.tearDown()
    }

    // Negative. OC: AC3. A paused reader must not be handed over to HD behind their back.
    // Red if the `isPlaying` guard in handleAppleSentenceBoundary is removed (HD would be built).
    @Test func aBoundaryWhilePausedNeverBuildsOrStartsHD() async throws {
        let root = qaTempRoot("paused")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        let synth = QASynth()
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil, hdStore: store,
                                                hdEngineFactory: { _ in self.frozenEngine(synth) })
        try await env.loadAndPickBigChapter()
        env.session.play()
        env.session.pause()
        #expect(env.session.isPlaying == false)
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        store.refresh()
        for _ in 0..<30 {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(synth.placements.isEmpty)       // factory never ran: HD engine not even built
        #expect(synth.texts.isEmpty)
        #expect(env.session.isPlaying == false)
        await env.tearDown()
    }

    // Negative. OC: AC1/AC3. The model arriving must not override an explicit OFF.
    // Red if shouldUseHD or the boundary handler stopped reading the switch.
    @Test func explicitOffIgnoresAModelThatArrives() async throws {
        let root = qaTempRoot("off")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        let synth = QASynth()
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: false, hdStore: store,
                                                hdEngineFactory: { _ in self.frozenEngine(synth) })
        try await env.loadAndPickBigChapter()
        env.session.play()
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        store.refresh()
        for _ in 0..<30 {
            env.session.appleEngine.onSentenceFinished?(12)
            try? await Task.sleep(for: .milliseconds(10))
        }
        // Apple's own "audio began" may move the phase on to .playing; what matters is HD never took it.
        #expect(env.session.playbackPhase != .preparingVoice)
        #expect(synth.placements.isEmpty)
        #expect(synth.texts.isEmpty)
        #expect(env.session.isPlaying)
        #expect(env.session.hdVoiceEnabled == false)
        await env.tearDown()
    }

    // OC: AC1 + user switch mid-narration. HD speaking, user turns it off: Apple takes over at once,
    // HD is silent, the choice persists (fresh settings instance), and turning it back on returns to HD.
    // Red if setHDVoiceEnabled stops persisting, or restartIfEngineChanges stops stopping HD.
    @Test func switchingHDOffMidNarrationHandsToAppleAndPersistsThenBackOn() async throws {
        let synth = QASynth()
        let hdBox = QABox<PocketSpeechEngine>()
        let env = try HDReadingSessionTests.Env(installModels: true, enabled: nil, hdEngineFactory: { _ in
            let e = self.frozenEngine(synth); hdBox.value = e; return e
        })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase != .synthesizing)       // HD by default
        await qaWait { hdBox.value?.isSpeaking == true }
        #expect(hdBox.value?.isSpeaking == true)

        env.session.setHDVoiceEnabled(false)
        #expect(env.session.hdVoiceEnabled == false)
        #expect(HDVoiceSettings().isEnabled == false)
        #expect(env.session.playbackPhase == .synthesizing)       // Apple carries on
        #expect(env.session.isPlaying)
        #expect(hdBox.value?.isSpeaking == false)                 // HD is not talking over it

        env.session.setHDVoiceEnabled(true)
        #expect(HDVoiceSettings().isEnabled == true)
        #expect(env.session.playbackPhase != .synthesizing)       // installed: straight back to HD
        #expect(env.session.isPlaying)
        await env.tearDown()
    }

    // OC: AC4 (delete). Deleting the voice while HD speaks: models gone, Apple keeps narrating, and
    // the pause that stops auto-download is persisted. Counterpart without the pause proves the pause
    // is the only thing holding the gate shut. Red if deleteHDVoice stops setting the pause, stops
    // handing to Apple, or HDVoiceModelStore.delete leaves the files.
    @Test func deletingTheVoiceMidHDNarrationFallsToAppleRemovesFilesAndStopsAutoDownload() async throws {
        let root = qaTempRoot("delete")
        defer { try? FileManager.default.removeItem(at: root) }
        try HDReadingSessionTests.Env.writeFakeModels(into: root)
        let store = HDVoiceModelStore(rootDirectory: root)
        #expect(store.isInstalled)
        let synth = QASynth()
        let env = try HDReadingSessionTests.Env(installModels: false, enabled: nil, hdStore: store,
                                                hdEngineFactory: { _ in self.frozenEngine(synth) })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase != .synthesizing)

        let gateBefore = HDDownloadGate.decide(enabled: true, installed: false, downloading: false,
                                               paused: false, network: .wifi, allowsCellular: false)
        #expect(gateBefore == .start)                             // control: not paused would download

        env.session.deleteHDVoice()
        #expect(store.isInstalled == false)
        #expect(FileManager.default.fileExists(atPath: HDVoiceModelStore.languageRoot(in: root).path) == false)
        #expect(env.session.playbackPhase == .synthesizing)       // Apple continues
        #expect(env.session.isPlaying)
        let fresh = HDVoiceSettings()
        #expect(fresh.isAutoDownloadPaused == true)
        #expect(fresh.isEnabled == true)                          // delete is not "turn HD off"
        let gateAfter = HDDownloadGate.decide(enabled: fresh.isEnabled, installed: store.isInstalled,
                                              downloading: store.isDownloading, paused: fresh.isAutoDownloadPaused,
                                              network: .wifi, allowsCellular: false)
        #expect(gateAfter == .idle)
        await env.tearDown()
    }

    // OC: NAR-8 AC7 "an older Prefer HD voice value saved by an earlier version is ignored".
    // A stored legacy preferHDVoice=false must not route to Apple: HD is installed and the one switch
    // is unset (ON), so the session must choose HD (phase is not .synthesizing). Red if any routing
    // code (shouldUseHD, LibraryStore) starts reading the legacy "preferHDVoice" key again.
    @Test func aStoredLegacyPreferHDVoiceOffIsIgnoredAndHDNarrates() async throws {
        let key = "preferHDVoice"
        let saved = UserDefaults.standard.object(forKey: key)
        defer { if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) } }
        UserDefaults.standard.set(false, forKey: key)
        let synth = QASynth()
        let env = try HDReadingSessionTests.Env(installModels: true, enabled: nil, hdEngineFactory: { _ in
            self.frozenEngine(synth)
        })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.hdVoiceEnabled == true)
        #expect(env.session.playbackPhase != .synthesizing)
        await qaWait { !synth.texts.isEmpty }
        #expect(synth.texts.count >= 1)             // the HD engine really spoke
        await env.tearDown()
    }
}

// MARK: - NAR-8 AC8 (C1): crash vs OS kill, driven through the real lifecycle marker

/// One process life, the way CadenceApp.init does it: recover from the previous life first, THEN
/// start the background marker. `center` stands in for the app's NotificationCenter.
private struct QALife {
    let settings: HDVoiceSettings
    let center = NotificationCenter()
    let marker: HDBackgroundMarker
    let recovered: Bool
    init(_ d: UserDefaults) {
        settings = HDVoiceSettings(defaults: d)
        recovered = settings.recoverFromCrashIfNeeded()
        marker = HDBackgroundMarker(settings: settings, center: center, isInBackground: false)
    }
    func goBackground() { center.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
    func returnToForeground() { center.post(name: UIApplication.willEnterForegroundNotification, object: nil) }
    func becomeActive() { center.post(name: UIApplication.didBecomeActiveNotification, object: nil) }
}

struct QAHDCrashSentinelTests {

    // OC: AC8 "A quit while the app was open turns HD off at once". Red if recoverFromCrashIfNeeded
    // stops disabling when the in-background mark is false, or stops writing the explicit false/reason.
    @Test func aDeathInTheForegroundTurnsHDOffAtOnceWithTheCrashMessage() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d)
        life1.settings.beginAttempt()                       // synthesis in flight, app in front, then it dies
        let life2 = QALife(d)
        #expect(life2.recovered == true)
        let fresh = HDVoiceSettings(defaults: d)
        #expect(fresh.isEnabled == false)
        #expect(fresh.autoDisabledReason == "HD Voice was turned off because the app quit unexpectedly while it was running. Reading continues with the standard voice. You can turn HD Voice back on to try again.")
        #expect(fresh.ambiguousDeaths == 0)
        #expect(QALife(d).recovered == false)               // and it stays off next launch
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
    }

    // OC: AC8 "HD stays on" + "shows no message". One death while backgrounded: HD still on, no
    // quit-unexpectedly text anywhere, the unset switch was not turned into a stored value, and the
    // death is remembered for the next one. Red if the in-background mark is not honored (HD off), or
    // a reason is written for the forgiven death.
    @Test func oneDeathInTheBackgroundLeavesHDOnAndShowsNoMessage() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d)
        life1.goBackground()
        life1.settings.beginAttempt()
        let life2 = QALife(d)
        let fresh = HDVoiceSettings(defaults: d)
        #expect(fresh.isEnabled == true)
        #expect(fresh.autoDisabledReason == nil)
        #expect(fresh.lastFailure == nil)
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) == nil)
        #expect(fresh.ambiguousDeaths == 1)
        #expect(fresh.attemptDepth == 0)
        withExtendedLifetime(life2) {}
    }

    // OC: AC8 "twice in a row ... turned off and the reason is shown". Red if the limit is raised
    // above 2, the count is not persisted across launches, or the message loses "twice in a row".
    @Test func twoBackgroundDeathsInARowTurnHDOffWithTheTwiceMessage() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d); life1.goBackground(); life1.settings.beginAttempt()
        let life2 = QALife(d)
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)         // first is forgiven
        life2.goBackground(); life2.settings.beginAttempt()             // second death, again in the background
        let life3 = QALife(d)
        let fresh = HDVoiceSettings(defaults: d)
        #expect(fresh.isEnabled == false)
        #expect(fresh.autoDisabledReason?.contains("twice in a row") == true)
        #expect(fresh.ambiguousDeaths == 0)
        #expect(QALife(d).recovered == false)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        withExtendedLifetime(life3) {}
    }

    // OC: AC8 "with no successful background narration between". A background synthesis that
    // completes between two background deaths resets the count, so the second death is forgiven too.
    // Red if recordHealthyBackgroundSynthesis stops clearing the count.
    @Test func aHealthyBackgroundSynthesisBetweenDeathsResetsTheCount() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d); life1.goBackground(); life1.settings.beginAttempt()
        let life2 = QALife(d)
        life2.goBackground()
        life2.settings.beginAttempt(); life2.settings.endAttempt()      // a synthesis that completed
        life2.settings.recordHealthyBackgroundSynthesis()
        #expect(HDVoiceSettings(defaults: d).ambiguousDeaths == 0)
        life2.settings.beginAttempt()                                   // next one dies in the background
        let life3 = QALife(d)
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)
        #expect(HDVoiceSettings(defaults: d).ambiguousDeaths == 1)
        withExtendedLifetime(life3) {}
    }

    // Negative: a healthy FOREGROUND synthesis says nothing about the background, so it must not
    // clear the count (AC8 says "successful background narration"). Red if the in-background guard
    // in recordHealthyBackgroundSynthesis is dropped.
    @Test func aHealthyForegroundSynthesisDoesNotResetTheCount() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d); life1.goBackground(); life1.settings.beginAttempt()
        let life2 = QALife(d)
        life2.settings.recordHealthyBackgroundSynthesis()               // app is in front: no effect
        #expect(HDVoiceSettings(defaults: d).ambiguousDeaths == 1)
        life2.goBackground(); life2.settings.beginAttempt()
        _ = QALife(d)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
    }

    // OC: the marker must flip back to foreground on either UIKit return notification, or a crash
    // after returning to the app would be forgiven as an OS kill. Red if either observer is removed
    // from HDBackgroundMarker.
    @Test(arguments: ["willEnterForeground", "didBecomeActive"])
    func returningToTheForegroundMakesALaterDeathACrash(_ how: String) {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d)
        life1.goBackground()
        how == "willEnterForeground" ? life1.returnToForeground() : life1.becomeActive()
        life1.settings.beginAttempt()
        _ = QALife(d)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        #expect(HDVoiceSettings(defaults: d).autoDisabledReason?.contains("twice") == false)
    }

    // Boundary: nothing in flight is never a death, whatever the mark says.
    @Test func noOpenBracketIsNeverADeathEvenWhenBackgrounded() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let life1 = QALife(d); life1.goBackground()
        life1.settings.beginAttempt(); life1.settings.endAttempt()
        let life2 = QALife(d)
        #expect(life2.recovered == false)
        #expect(HDVoiceSettings(defaults: d).ambiguousDeaths == 0)
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)
    }

    // Caller trace (task 2): the only production caller is CadenceApp.init and it discards the
    // Bool. A user-visible message exists only via autoDisabledReason / lastFailure (ReadingSession
    // init -> hdNotice). After a forgiven background death a REAL session must show no notice and
    // keep HD on. Red if the first forgiven death ever wrote a reason or flipped the switch.
    @MainActor
    @Test func afterAForgivenBackgroundDeathARealSessionShowsNoNoticeAndHDIsOn() async throws {
        let ud = UserDefaults.standard
        let extra = [HDVoiceSettings.inBackgroundKey, HDVoiceSettings.ambiguousDeathsKey]
        let savedExtra = extra.map { ($0, ud.object(forKey: $0)) }
        defer { for (k, v) in savedExtra { if let v { ud.set(v, forKey: k) } else { ud.removeObject(forKey: k) } } }
        let env = try HDReadingSessionTests.Env(installModels: true, enabled: nil, hdEngineFactory: { _ in
            PocketSpeechEngine(synthesizer: QASynth(), aligner: nil, output: QAFrozenOutput(),
                               notificationCenter: NotificationCenter(), isInBackground: { false })
        })
        HDVoiceSettings().setAppInBackground(true)
        HDVoiceSettings().beginAttempt()
        #expect(HDVoiceSettings().recoverFromCrashIfNeeded() == true)   // the Bool CadenceApp discards
        let session2 = ReadingSession(book: env.session.book, context: ModelContext(env.container), library: env.library,
                                      notificationCenter: NotificationCenter(), hdStore: env.session.hdStore)
        #expect(session2.hdNotice == nil)
        #expect(session2.hdVoiceEnabled == true)
        await env.tearDown()
    }
}

// MARK: - NAR-8 AC2 (Wi-Fi): a running automatic download follows the network; a forced one never pauses

@MainActor
private final class QAStubStore: HDModelDownloading {
    var isInstalled = false
    var isDownloading = false
    private(set) var starts = 0
    private(set) var pauses = 0
    private(set) var cancels = 0
    var pauseLatency: Duration = .milliseconds(1)
    func startDownload() { starts += 1; isDownloading = true }
    func cancelDownload() { cancels += 1; isDownloading = false }
    func pauseDownload() async {
        try? await Task.sleep(for: pauseLatency)
        isDownloading = false
        pauses += 1
    }
}

@Suite(.serialized) @MainActor
struct QAHDWifiFollowTests {

    private struct Rig {
        let dl: HDVoiceAutoDownloader
        let store: QAStubStore
        let net: QANetwork
        let settings: HDVoiceSettings
        let cleanup: () -> Void
    }

    private func rig(_ c: NetworkCondition, allowsCellular: Bool = false) -> Rig {
        let (d, cleanup) = qaDefaults()
        let settings = HDVoiceSettings(defaults: d)
        settings.allowsCellularDownload = allowsCellular
        let store = QAStubStore()
        let net = QANetwork(c)
        let dl = HDVoiceAutoDownloader(store: store, settings: settings, monitor: net)
        return Rig(dl: dl, store: store, net: net, settings: settings, cleanup: cleanup)
    }

    // OC: AC2 Wi-Fi only. Wi-Fi starts it, a drop to cellular pauses it, Wi-Fi's return resumes it
    // exactly once (2 starts total, 1 pause), and repeated Wi-Fi signals afterwards add nothing.
    // Red if pauseForNetwork is not called, or if the resume starts twice.
    @Test func wifiDropsToCellularPausesThenWifiBackResumesExactlyOnce() async {
        let r = rig(.wifi); defer { r.cleanup() }
        r.dl.start()
        #expect(r.store.starts == 1)
        r.net.change(to: .cellular)
        await qaWait { r.store.pauses == 1 }
        #expect(r.store.pauses == 1)
        #expect(r.store.isDownloading == false)
        #expect(r.dl.isWaitingForNetwork == true)
        #expect(r.store.starts == 1)                       // no restart on cellular
        r.net.change(to: .wifi)
        #expect(r.store.starts == 2)
        #expect(r.store.isDownloading == true)
        r.net.change(to: .wifi); r.dl.evaluate()
        #expect(r.store.starts == 2)
        #expect(r.store.pauses == 1)
        #expect(r.dl.isWaitingForNetwork == false)
    }

    // Boundary: offline is not startable and pauses a running one; nothing restarts until Wi-Fi.
    @Test func goingOfflinePausesAndNothingStartsUntilWifi() async {
        let r = rig(.wifi); defer { r.cleanup() }
        r.dl.start()
        r.net.change(to: .offline)
        await qaWait { r.store.pauses == 1 }
        r.net.change(to: .offline); r.dl.evaluate()
        #expect(r.store.pauses == 1)
        #expect(r.store.starts == 1)
        r.net.change(to: .wifi)
        #expect(r.store.starts == 2)
    }

    // OC: AC2 "a user-forced download is never paused". The user tapped Download on cellular, then
    // the network flaps through offline and cellular and Wi-Fi: no pause, no extra start, still running.
    // Red if the `!isUserForced` guard in evaluate() is removed.
    @Test func aUserForcedDownloadOnCellularIsNeverPausedByNetworkChanges() async {
        let r = rig(.cellular); defer { r.cleanup() }
        r.dl.start()
        #expect(r.store.starts == 0)                       // auto: waiting on cellular
        r.dl.userStartedDownload()
        #expect(r.store.starts == 1)
        for n in [NetworkCondition.offline, .cellular, .wifi, .offline, .cellular] { r.net.change(to: n) }
        r.dl.evaluate()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.store.pauses == 0)
        #expect(r.store.cancels == 0)
        #expect(r.store.isDownloading == true)
        #expect(r.store.starts == 1)
    }

    // Boundary: the user allowed cellular, so cellular suits and the running download is not paused.
    // Red if networkSuits ignores allowsCellularDownload on the continue path.
    @Test func cellularAllowedKeepsARunningDownloadGoing() async {
        let r = rig(.wifi, allowsCellular: true); defer { r.cleanup() }
        r.dl.start()
        r.net.change(to: .cellular)
        try? await Task.sleep(for: .milliseconds(60))
        #expect(r.store.pauses == 0)
        #expect(r.store.isDownloading == true)
        #expect(r.store.starts == 1)
    }

    // Race: Wi-Fi comes back while the pause is still stopping. Exactly one restart, after the
    // pause finishes (never a second download beside the stopping one).
    // Red if evaluate() ignores `isDownloading` while a pause is in flight, or drops the re-evaluate after it.
    @Test func wifiReturningWhilePausingResumesOnceAfterThePauseCompletes() async {
        let r = rig(.wifi); defer { r.cleanup() }
        r.store.pauseLatency = .milliseconds(80)
        r.dl.start()
        r.net.change(to: .cellular)
        r.net.change(to: .wifi)                            // pause still in flight
        #expect(r.store.starts == 1)
        await qaWait { r.store.starts == 2 }
        #expect(r.store.pauses == 1)
        #expect(r.store.starts == 2)
        #expect(r.store.isDownloading == true)
    }

    // OC: AC7 (both toggles drive one key through setHDEnabled). Turning HD off while a download
    // runs stops it and persists an explicit off through a FRESH settings instance; on again with a
    // missing model starts exactly one new download. Red if setHDEnabled stops cancelling or writing.
    @Test func settingHDOffCancelsTheDownloadAndOnRestartsIt() {
        let (d, cleanup) = qaDefaults(); defer { cleanup() }
        let settings = HDVoiceSettings(defaults: d)
        let store = QAStubStore()
        let net = QANetwork(.wifi)
        let dl = HDVoiceAutoDownloader(store: store, settings: settings, monitor: net)
        dl.start()
        #expect(store.starts == 1)
        dl.setHDEnabled(false)
        #expect(store.cancels == 1)
        #expect(store.isDownloading == false)
        #expect(HDVoiceSettings(defaults: d).isEnabled == false)
        #expect(d.object(forKey: HDVoiceSettings.enabledKey) as? Bool == false)
        dl.setHDEnabled(true)
        #expect(HDVoiceSettings(defaults: d).isEnabled == true)
        #expect(store.starts == 2)
    }
}

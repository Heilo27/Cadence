import Testing
import Foundation
import AVFoundation
@testable import Cadence

private final class RestartScriptedSynth: SpeechSynthesizing, @unchecked Sendable {
    var delegate: (any AVSpeechSynthesizerDelegate)?
    private let handle = AVSpeechSynthesizer()
    private(set) var queue: [AVSpeechUtterance] = []
    private(set) var active: AVSpeechUtterance?
    private(set) var history: [AVSpeechUtterance] = []
    private(set) var stopCalls = 0
    private(set) var pauseCalls = 0
    private(set) var continueCalls = 0
    private(set) var doubleSpeaks = 0

    var isSpeaking: Bool { active != nil }

    func speak(_ utterance: AVSpeechUtterance) {
        if history.contains(where: { $0 === utterance }) { doubleSpeaks += 1 }
        history.append(utterance)
        queue.append(utterance)
    }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        stopCalls += 1
        let had = active != nil || !queue.isEmpty
        queue.removeAll()
        active = nil
        return had
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        pauseCalls += 1
        return active != nil
    }

    func continueSpeaking() -> Bool {
        continueCalls += 1
        return true
    }

    func startNext() {
        guard active == nil, !queue.isEmpty else { return }
        let next = queue.removeFirst()
        active = next
        delegate?.speechSynthesizer?(handle, didStart: next)
    }

    func finishActive() {
        guard let done = active else { return }
        active = nil
        delegate?.speechSynthesizer?(handle, didFinish: done)
    }

    func deliverStaleStart(_ utterance: AVSpeechUtterance) {
        delegate?.speechSynthesizer?(handle, didStart: utterance)
    }

    func deliverStaleFinish(_ utterance: AVSpeechUtterance) {
        delegate?.speechSynthesizer?(handle, didFinish: utterance)
    }
}

@MainActor
private final class RestartFakeBackend: NarrationKeepAliveBackend {
    private(set) var isRunning = false
    let source = NSObject()
    var configurationChangeSource: AnyObject { source }
    func start() throws { isRunning = true }
    func stop() { isRunning = false }
}

@MainActor
private func drainMainActor() async {
    for _ in 0..<40 { await Task.yield() }
}

private let restartText = "The captain walked slowly across the quiet deck. The sea was calm and grey. "
    + "Nobody spoke for a long while. Then the first bell rang out over the water. "
    + "She turned and looked back at the harbour lights fading behind them."

@MainActor
private func restartRig() -> (engine: AppleSpeechEngine, synth: RestartScriptedSynth, backend: RestartFakeBackend) {
    let backend = RestartFakeBackend()
    let synth = RestartScriptedSynth()
    let engine = AppleSpeechEngine()
    engine.sessionControl = .init(activate: {}, deactivate: {})
    engine.keepAlive = NarrationKeepAlive(backend: backend, center: NotificationCenter())
    engine.synth = synth
    return (engine, synth, backend)
}

@MainActor
private func restartSpeak(_ engine: AppleSpeechEngine, from token: Int) {
    engine.speak(text: restartText, tokens: Tokenizer.tokenize(restartText), from: token, rate: 1, gender: .female)
}

private func spokenText(_ utterances: [AVSpeechUtterance]) -> String {
    utterances.map(\.speechString).joined(separator: " | ")
}

@Suite(.serialized) @MainActor
struct AppleSpeechRestartInterleavingTests {

    @Test func restartBeforeTheFirstUtteranceStartsQueuesOnlyTheNewRun() async {
        let (engine, synth, _) = restartRig()
        restartSpeak(engine, from: 0)
        #expect(synth.queue.count == 4)
        #expect(spokenText(synth.queue).contains("captain"))

        restartSpeak(engine, from: 14)
        #expect(synth.queue.count == 3)
        #expect(spokenText(synth.queue).contains("Nobody spoke"))
        #expect(!spokenText(synth.queue).contains("captain"))
        #expect(!spokenText(synth.queue).contains("calm and grey"))
        #expect(synth.doubleSpeaks == 0)
    }

    @Test func restartAfterTheFirstUtteranceStartedCancelsItAndQueuesOnlyTheNewRun() async {
        let (engine, synth, _) = restartRig()
        restartSpeak(engine, from: 0)
        synth.startNext()
        await drainMainActor()
        #expect(synth.active != nil)

        restartSpeak(engine, from: 14)
        #expect(synth.active == nil)
        #expect(synth.queue.count == 3)
        #expect(!spokenText(synth.queue).contains("captain"))
        #expect(synth.doubleSpeaks == 0)
    }

    @Test func noUtteranceInstanceIsEverSpokenTwiceAcrossRestartsPausesAndResumes() async {
        let (engine, synth, _) = restartRig()
        restartSpeak(engine, from: 0)
        engine.pause()
        engine.resume()
        restartSpeak(engine, from: 8)
        synth.startNext()
        await drainMainActor()
        engine.pause()
        restartSpeak(engine, from: 14)
        engine.resume()
        synth.startNext()
        synth.finishActive()
        await drainMainActor()
        engine.stop()
        restartSpeak(engine, from: 0)

        #expect(synth.doubleSpeaks == 0)
        let expectedSpoken: Int = 15
        #expect(synth.history.count == expectedSpoken)
    }

    @Test func aFinishCallbackFromTheSupersededRunDoesNotShiftTheNewRunsSentenceBoundaries() async {
        let (engine, synth, _) = restartRig()
        var boundaries: [Int] = []
        engine.onSentenceFinished = { boundaries.append($0) }

        restartSpeak(engine, from: 0)
        synth.startNext()
        let superseded = synth.active!
        restartSpeak(engine, from: 0)
        synth.deliverStaleFinish(superseded)
        await drainMainActor()
        #expect(boundaries.isEmpty)

        synth.startNext()
        synth.finishActive()
        await drainMainActor()
        withKnownIssue("a didFinish from the superseded run is counted against the new run, so the boundary skips a sentence") {
            #expect(boundaries == [8])
        }
    }

    @Test func aStartCallbackFromTheSupersededRunDoesNotAnnounceAudioForTheNewRun() async {
        let (engine, synth, _) = restartRig()
        var began = 0
        engine.onDidBeginAudio = { began += 1 }

        restartSpeak(engine, from: 0)
        synth.startNext()
        await drainMainActor()
        #expect(began == 1)
        let superseded = synth.history[0]

        restartSpeak(engine, from: 0)
        synth.deliverStaleStart(superseded)
        await drainMainActor()
        withKnownIssue("a didStart from the superseded run announces audio for the new run before it has started") {
            #expect(began == 1)
        }
    }

    @Test func aFinishCallbackFromTheSupersededLastUtteranceNeverEndsTheChapter() async {
        let (engine, synth, _) = restartRig()
        var chapterEnds = 0
        engine.onFinishChapter = { chapterEnds += 1 }

        restartSpeak(engine, from: 29)
        let supersededLast = synth.queue[0]
        restartSpeak(engine, from: 0)
        synth.deliverStaleFinish(supersededLast)
        await drainMainActor()
        #expect(chapterEnds == 0)
        withKnownIssue("a didFinish from the superseded run is counted against the new run, so the look-ahead overruns by one") {
            #expect(synth.queue.count == 4)
        }
    }

    @Test func aFullRunAfterARestartReportsEachBoundaryOnceAndEndsTheChapterOnce() async {
        let (engine, synth, _) = restartRig()
        var boundaries: [Int] = []
        var chapterEnds = 0
        engine.onSentenceFinished = { boundaries.append($0) }
        engine.onFinishChapter = { chapterEnds += 1 }

        restartSpeak(engine, from: 0)
        restartSpeak(engine, from: 14)
        var guardCount = 0
        while (synth.active != nil || !synth.queue.isEmpty), guardCount < 20 {
            synth.startNext()
            synth.finishActive()
            await drainMainActor()
            guardCount += 1
        }
        #expect(boundaries == [20, 29])
        #expect(chapterEnds == 1)
        #expect(synth.queue.isEmpty)
        #expect(synth.doubleSpeaks == 0)
    }

    @Test func restartingWhilePausedThenResumingQueuesASingleRun() async {
        let (engine, synth, backend) = restartRig()
        restartSpeak(engine, from: 0)
        synth.startNext()
        await drainMainActor()
        engine.pause()
        #expect(engine.paused)
        #expect(!backend.isRunning)

        restartSpeak(engine, from: 14)
        #expect(!engine.paused)
        #expect(synth.queue.count == 3)

        engine.resume()
        #expect(synth.queue.count == 3)
        #expect(synth.continueCalls == 1)
        #expect(backend.isRunning)
        #expect(synth.doubleSpeaks == 0)
    }

    @Test func resumingAfterStopQueuesNothingAndNeverEndsTheChapter() async {
        let (engine, synth, _) = restartRig()
        var chapterEnds = 0
        engine.onFinishChapter = { chapterEnds += 1 }
        restartSpeak(engine, from: 0)
        engine.stop()
        #expect(synth.queue.isEmpty)

        engine.resume()
        await drainMainActor()
        #expect(synth.queue.isEmpty)
        #expect(chapterEnds == 0)
    }

    @Test func pausingWhileTheFirstUtteranceIsStillQueuedKeepsTheQueueAndDoesNotRefill() async {
        let (engine, synth, _) = restartRig()
        restartSpeak(engine, from: 0)
        engine.pause()
        #expect(synth.queue.count == 4)
        engine.resume()
        #expect(synth.queue.count == 4)
        #expect(synth.doubleSpeaks == 0)
    }
}

extension HDReadingSessionTests {

    @Test func changingTheRateBeforeAnyUtteranceStartsLeavesOnlyNewRateUtterancesQueued() async throws {
        let env = try Env(installModels: false, enabled: nil, notificationCenter: NotificationCenter())
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        let firstRun = synth.queue
        #expect(firstRun.count == 4)
        #expect(synth.active == nil)

        env.session.setSpeechRate(1.5)
        let survivors = synth.queue.filter { queued in firstRun.contains { $0 === queued } }
        #expect(survivors.isEmpty)
        #expect(synth.stopCalls >= 1)
        #expect(synth.queue.count == 4)
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }

    @Test func seekingBeforeAnyUtteranceStartsQueuesOnlyTheLookAheadFromTheNewPosition() async throws {
        let env = try Env(installModels: false, enabled: nil, notificationCenter: NotificationCenter())
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        let before = synth.history.count
        env.session.seekToWord(20)
        #expect(synth.queue.count == 4)
        #expect(synth.history.count - before == 4)
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }

    @Test func pausingAndRemotePlayResumesTheSameQueueWithoutRespeaking() async throws {
        let env = try Env(installModels: false, enabled: nil, notificationCenter: NotificationCenter())
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        let spokenBefore = synth.history.count
        env.session.pause()
        #expect(env.session.isPaused)
        env.session.remotePlay()
        #expect(env.session.isPlaying)
        #expect(synth.continueCalls == 1)
        #expect(synth.history.count == spokenBefore)
        #expect(synth.queue.count == 4)
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }

    @Test func pausingAndPressingPlayRestartsWithoutLeavingThePausedRunQueued() async throws {
        let env = try Env(installModels: false, enabled: nil, notificationCenter: NotificationCenter())
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        let pausedRun = synth.queue
        env.session.pause()
        env.session.play()
        #expect(env.session.isPlaying)
        #expect(synth.queue.count == 4)
        #expect(!synth.queue.contains { q in pausedRun.contains { $0 === q } })
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }

    @Test func aCallInterruptionThatEndsWithResumeContinuesTheQueueWithoutRespeaking() async throws {
        let center = NotificationCenter()
        let env = try Env(installModels: false, enabled: nil, notificationCenter: center)
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()

        env.session.play()
        env.session.appleEngine.onDidBeginAudio?()
        let spokenBefore = synth.history.count
        center.post(Notification(name: AVAudioSession.interruptionNotification, object: nil,
                                 userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]))
        #expect(env.session.isPaused)
        center.post(Notification(name: AVAudioSession.interruptionNotification, object: nil,
                                 userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue]))
        #expect(env.session.isPlaying)
        #expect(synth.continueCalls == 1)
        #expect(synth.history.count == spokenBefore)
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }

    @Test func changingChapterWhilePlayingBeforeAnyUtteranceStartsQueuesOnlyTheNewChapter() async throws {
        let env = try Env(installModels: false, enabled: nil, notificationCenter: NotificationCenter())
        let synth = RestartScriptedSynth()
        env.session.appleEngine.synth = synth
        try await env.loadAndPickBigChapter()
        let chapters = try #require(env.session.documentChapters)
        let target = try #require(chapters.indices.first { $0 != env.session.chapterIndex && chapters[$0].words.count >= 8 })

        env.session.play()
        let firstRun = synth.queue
        env.session.goToChapter(target)
        #expect(env.session.chapterIndex == target)
        #expect(synth.queue.count <= 4)
        #expect(!synth.queue.contains { q in firstRun.contains { $0 === q } })
        #expect(synth.doubleSpeaks == 0)
        await env.tearDown()
    }
}

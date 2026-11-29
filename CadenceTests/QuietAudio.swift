import Testing
import Foundation
import AVFoundation
@testable import Cadence

final class QuietSynth: SpeechSynthesizing, @unchecked Sendable {
    var delegate: (any AVSpeechSynthesizerDelegate)?
    private(set) var queue: [AVSpeechUtterance] = []
    var isSpeaking: Bool { false }

    func speak(_ utterance: AVSpeechUtterance) { queue.append(utterance) }

    @discardableResult
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        let hadQueue = !queue.isEmpty
        queue.removeAll()
        return hadQueue
    }

    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool { false }
    @discardableResult func continueSpeaking() -> Bool { true }
}

@MainActor
final class QuietKeepAliveBackend: NarrationKeepAliveBackend {
    private(set) var isRunning = false
    let source = NSObject()
    var configurationChangeSource: AnyObject { source }
    func start() throws { isRunning = true }
    func stop() { isRunning = false }
}

enum QuietAudio {
    static let noSession = AppleSpeechEngine.SessionControl(activate: {}, deactivate: {})

    @MainActor
    static func keepAlive() -> NarrationKeepAlive {
        NarrationKeepAlive(backend: QuietKeepAliveBackend(), center: NotificationCenter())
    }

    @MainActor
    static func appleEngine(synth: any SpeechSynthesizing = QuietSynth(),
                            sessionControl: AppleSpeechEngine.SessionControl = noSession) -> AppleSpeechEngine {
        AppleSpeechEngine(synth: synth, sessionControl: sessionControl, keepAlive: keepAlive())
    }
}

actor RealAudioGate {
    static let shared = RealAudioGate()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !held { held = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { held = false } else { waiters.removeFirst().resume() }
    }
}

struct RealAudioTrait: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal static var holdsGate = false

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        guard testCase != nil, !Self.holdsGate else { try await function(); return }
        await RealAudioGate.shared.acquire()
        do {
            try await Self.$holdsGate.withValue(true) { try await function() }
        } catch {
            await RealAudioGate.shared.release()
            throw error
        }
        await RealAudioGate.shared.release()
    }
}

extension Trait where Self == RealAudioTrait {
    static var realAudio: Self { RealAudioTrait() }
}

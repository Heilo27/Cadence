import Testing
import Foundation
@testable import Cadence

/// Req 6: the crash sentinel brackets the native call. Real FluidAudio prepare() against an empty
/// directory cannot load (offline), throws, and must leave the sentinel cleared.
struct HDFluidSentinelTests {

    @Test func failedPrepareLeavesTheSentinelCleared() async {
        let name = "cadence.hd.sentinel.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        defer { d.removePersistentDomain(forName: name) }
        let settings = HDVoiceSettings(defaults: d)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hd-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let synth = FluidPocketSynthesizer(directory: dir, settings: settings)

        var threw = false
        do { try await synth.prepare() } catch { threw = true }

        #expect(threw)                              // nothing to load -> must surface an error, not hang
        #expect(settings.attemptDepth == 0)         // red if endAttempt() is not run on the error path
        #expect(HDVoiceSettings(defaults: d).attemptDepth == 0)   // and it is persisted, fresh instance
    }
}

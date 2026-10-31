import Testing
import AVFoundation
@testable import Cadence

/// Voice lookup goes through `AVSpeechSynthesisVoice(identifier:)` (iOS 26.0/26.1 regression:
/// the language lookup returns the default voice), falling back to the automatic pick.
@Suite(.serialized)
@MainActor
struct VoiceResolutionTests {

    private var installed: [AVSpeechSynthesisVoice] { SpeechTuning.allVoices() }

    @Test func identifierReturnsExactlyThatVoice() throws {
        // Choose a voice that is NOT what the automatic pick would return, so a pass can't be
        // the fallback happening to agree.
        let auto = SpeechTuning.resolveVoice(for: .female)
        let other = try #require(installed.first { $0.identifier != auto?.identifier },
                                 "need a second installed voice")
        let got = SpeechTuning.resolveVoice(identifier: other.identifier, gender: .female)
        #expect(got?.identifier == other.identifier)
    }

    @Test func unknownIdentifierFallsBackToAutomaticPick() {
        let auto = SpeechTuning.resolveVoice(for: .male)
        let got = SpeechTuning.resolveVoice(identifier: "com.example.no-such-voice", gender: .male)
        #expect(got?.identifier == auto?.identifier)
    }

    @Test func nilAndEmptyIdentifierFallBack() {
        let auto = SpeechTuning.resolveVoice(for: .female)
        #expect(SpeechTuning.resolveVoice(identifier: nil, gender: .female)?.identifier == auto?.identifier)
        #expect(SpeechTuning.resolveVoice(identifier: "", gender: .female)?.identifier == auto?.identifier)
        #expect(SpeechTuning.voice(identifier: nil) == nil)
        #expect(SpeechTuning.voice(identifier: "") == nil)
    }

    @Test func automaticPickIsStillBestQuality() {
        let best = installed.filter { $0.language.hasPrefix("en") }.map(\.quality.rank).max()
        #expect(SpeechTuning.resolveVoice(for: .female)?.quality.rank == best)
    }

    @Test func utteranceUsesExplicitVoiceWhenGiven() throws {
        let auto = SpeechTuning.resolveVoice(for: .female)
        let other = try #require(installed.first { $0.identifier != auto?.identifier })
        let u = SpeechTuning.makeUtterance(ssml: "<speak>Hello.</speak>", gender: .female,
                                           rateMultiplier: 1.0, voice: other)
        #expect(u.voice?.identifier == other.identifier)
        let plain = SpeechTuning.makeUtterance(ssml: "<speak>Hello.</speak>", gender: .female, rateMultiplier: 1.0)
        #expect(plain.voice?.identifier == auto?.identifier)
    }
}

struct AppEnvironmentTests {
    @Test func detectsTestHostFromEnvironment() {
        #expect(AppEnvironment.isRunningTests(environment: ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]))
        #expect(!AppEnvironment.isRunningTests(environment: [:]))
    }

    @Test func thisRunIsDetectedAsATestRun() {
        #expect(AppEnvironment.isRunningTests)
    }
}

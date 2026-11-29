import Testing
import Foundation
import FluidAudio
import SwiftData
@testable import Cadence

/// Session-level HD routing. Every Env owns its model root, its UserDefaults suite, its
/// HDVoiceSettings and its HDVoiceAutoDownloader and hands them to the session, so suites running
/// in parallel never share HD state and the host app's real models and defaults are never touched.
/// Engine observed through playbackPhase: Apple -> .synthesizing, HD -> .preparingVoice.
@Suite(.serialized) @MainActor
struct HDReadingSessionTests {

    struct RefusedRealModelsRoot: Error {}

    @MainActor final class Env {
        let container: ModelContainer
        let library = LibraryStore()
        let session: ReadingSession
        let epub: URL
        let modelsRoot: URL
        let ownsModelsRoot: Bool
        let defaultsSuite: String
        let defaults: UserDefaults
        let settings: HDVoiceSettings
        let downloader: HDVoiceAutoDownloader
        nonisolated static let fakeMarker = ".cadence-test-fake-models"

        /// The file layout `HDVoiceModelStore` accepts as installed, with 1-byte stand-ins.
        /// Refuses the app's real model root.
        static func writeFakeModels(into root: URL) throws {
            guard root.standardizedFileURL.path != HDVoiceModelStore.defaultRoot.standardizedFileURL.path else {
                throw RefusedRealModelsRoot()
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent(fakeMarker))
            let lang = HDVoiceModelStore.languageRoot(in: root)
            for m in HDVoiceModelStore.requiredModels {
                try FileManager.default.createDirectory(at: lang.appendingPathComponent(m), withIntermediateDirectories: true)
            }
            let bin = lang.appendingPathComponent(ModelNames.PocketTTS.constantsBinDir)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            for v in HDVoiceSettings.allowedVoices { try Data([1]).write(to: bin.appendingPathComponent("\(v).safetensors")) }
        }

        init(installModels: Bool, enabled: Bool?, notificationCenter: NotificationCenter = .default,
             hdStore: HDVoiceModelStore? = nil,
             hdEngineFactory: ((HDVoiceModelStore) -> PocketSpeechEngine)? = nil,
             hdSettingsEngineFactory: ((HDVoiceModelStore, HDVoiceSettings) -> PocketSpeechEngine)? = nil,
             storedDefaults: [String: Any] = [:]) throws {
            let suite = "cadence.test.hd.\(UUID().uuidString)"
            let suiteDefaults = try #require(UserDefaults(suiteName: suite))
            suiteDefaults.removePersistentDomain(forName: suite)
            defaultsSuite = suite
            defaults = suiteDefaults
            settings = HDVoiceSettings(defaults: suiteDefaults)
            for (key, value) in storedDefaults { suiteDefaults.set(value, forKey: key) }
            if let enabled { suiteDefaults.set(enabled, forKey: HDVoiceSettings.enabledKey) }

            let root = hdStore?.rootDirectory
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("cadence-hd-\(UUID().uuidString)", isDirectory: true)
            modelsRoot = root
            ownsModelsRoot = hdStore == nil
            if installModels {
                try #require(root.standardizedFileURL.path != HDVoiceModelStore.defaultRoot.standardizedFileURL.path,
                             "real HD models root; refusing to touch it")
                try #require(!FileManager.default.fileExists(atPath: root.path), "fresh test root already exists")
                try Self.writeFakeModels(into: root)
            }
            let store = hdStore ?? HDVoiceModelStore(rootDirectory: root)
            downloader = HDVoiceAutoDownloader(store: store, settings: settings)
            let scoped = settings
            let factory = hdEngineFactory ?? hdSettingsEngineFactory.map { make in { store in make(store, scoped) } }

            let samples = try #require(Bundle.main.url(forResource: "SampleBooks", withExtension: nil))
            let candidates = try FileManager.default.contentsOfDirectory(at: samples, includingPropertiesForKeys: [.fileSizeKey])
                .filter { $0.pathExtension.lowercased() == "epub" }
                .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            let source = try #require(candidates.first, "no bundled sample EPUB")
            try FileManager.default.createDirectory(at: URL.booksDirectory, withIntermediateDirectories: true)
            let name = "hdtest-\(UUID().uuidString).epub"
            epub = URL.booksDirectory.appendingPathComponent(name)
            try FileManager.default.copyItem(at: source, to: epub)

            container = try ModelContainer(for: Schema([Book.self, ReadingProgress.self, Bookmark.self]),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = ModelContext(container)
            let book = Book(title: "HD Test", author: "QA", storedFilename: name)
            context.insert(book)
            session = ReadingSession(book: book, context: context, library: library,
                                     notificationCenter: notificationCenter, hdStore: store,
                                     hdSettings: settings, hdDownloader: downloader,
                                     hdEngineFactory: factory, appleEngine: QuietAudio.appleEngine())
        }

        func loadAndPickBigChapter() async throws {
            await session.load()
            let chapters = try #require(session.documentChapters)
            let idx = try #require(chapters.firstIndex { $0.words.count >= 40 }, "no chapter with 40+ words")
            session.goToChapter(idx)
            session.highlightedTokenIndex = 7
        }

        func tearDown() async {
            session.stopAudio()
            // let any abandoned native attempt unwind before restoring the host's state
            let deadline = ContinuousClock.now + .seconds(5)
            while settings.attemptDepth > 0, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
            try? FileManager.default.removeItem(at: epub)
            if ownsModelsRoot { try? FileManager.default.removeItem(at: modelsRoot) }
            defaults.removePersistentDomain(forName: defaultsSuite)
        }
    }

    // Req 1: an explicit OFF stays on Apple. Red if shouldUseHD stops checking hdSettings.isEnabled.
    @Test func settingOffNeverLeavesTheAppleEngineEvenWithModelsInstalled() async throws {
        let env = try Env(installModels: true, enabled: false)    // explicit off, models present
        try await env.loadAndPickBigChapter()
        #expect(env.session.hdVoiceEnabled == false)
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)       // Apple, not .preparingVoice
        #expect(env.session.isPlaying)
        env.session.pause()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        await env.tearDown()
    }

    // Red if shouldUseHD stops checking hdStore.isInstalled (would try to speak with no models).
    @Test func enabledButNotInstalledStaysOnApple() async throws {
        let env = try Env(installModels: false, enabled: true)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        await env.tearDown()
    }

    // Req 5: failure -> Apple from same word, reason recorded, no HD retry until toggled off/on.
    // Red if handleHDFailure drops hdFellBack = true, lastFailure, or the Apple switch.
    @Test func hdFailureFallsBackToAppleRecordsReasonAndDoesNotRetryUntilToggled() async throws {
        // The real synthesizer on the fake models (so the load really fails and the crash
        // sentinel is really bracketed), but a stub output: the real one starts an
        // AVAudioEngine, which on the simulator can block the main thread for good in the
        // audio daemon ("fetchWorkgroup: RPC timeout").
        let output = InterruptionOutput()
        let env = try Env(installModels: true, enabled: true, hdSettingsEngineFactory: { store, settings in
            PocketSpeechEngine(synthesizer: FluidPocketSynthesizer(directory: store.rootDirectory, settings: settings),
                               aligner: nil, output: output)
        })
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)     // HD was chosen (fake models fail to load)

        // when HD cannot load the (fake) models it must fail, never hang or go silent
        let deadline = ContinuousClock.now + .seconds(60)
        while env.session.hdNotice == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        let notice = try #require(env.session.hdNotice, "HD never reported a failure")
        #expect(notice.hasPrefix("HD Voice"))
        #expect(env.defaults.string(forKey: HDVoiceSettings.lastFailureKey) == notice)
        #expect([.synthesizing, .playing].contains(env.session.playbackPhase))       // continued on Apple, not idle/silent
        #expect(env.session.playbackError == nil)
        #expect(env.session.isPlaying)
        #expect(env.session.highlightedTokenIndex >= 7)           // never rewound
        #expect(env.settings.attemptDepth == 0)                   // sentinel balanced after the failed native call
        #expect(env.settings.isEnabled)                           // a runtime failure does not flip the user's switch

        // a persisted notice is what a new session shows
        let reopened = ReadingSession(book: env.session.book, context: ModelContext(env.container), library: LibraryStore(),
                                      hdStore: env.session.hdStore, hdSettings: env.settings, hdDownloader: env.downloader,
                                      appleEngine: QuietAudio.appleEngine())
        #expect(reopened.hdNotice == notice)

        // no HD retry in the same session
        env.session.stopAudio()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        env.session.stopAudio()

        // toggle off then on re-arms HD
        env.session.setHDVoiceEnabled(false)
        #expect(env.session.hdVoiceEnabled == false)
        env.session.setHDVoiceEnabled(true)
        #expect(env.session.hdNotice == nil)                      // stale notice cleared
        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)
        await env.tearDown()
    }

    // TASK-020: the DEBUG badge named the Apple voice ("Karen (Premium)") even while HD was speaking,
    // which read as "HD is not working". It must name the engine actually in use.
    // Red if activeEngineName goes back to reporting only AppleSpeechEngine.voiceInfo.
    @Test func theBadgeNamesTheEngineActuallySpeaking() async throws {
        let output = InterruptionOutput()
        let env = try Env(installModels: true, enabled: true, hdSettingsEngineFactory: { store, settings in
            PocketSpeechEngine(synthesizer: FluidPocketSynthesizer(directory: store.rootDirectory, settings: settings),
                               aligner: nil, output: output)
        })
        try await env.loadAndPickBigChapter()
        let appleName = env.session.activeEngineName
        #expect(!appleName.contains("HD"), "before HD is used the badge shows the Apple voice: \(appleName)")

        env.session.play()
        #expect(env.session.playbackPhase == .preparingVoice)     // HD was chosen
        #expect(env.session.activeEngineName == "HD (Pocket)")

        let deadline = ContinuousClock.now + .seconds(60)
        while env.session.hdNotice == nil, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        #expect(env.session.hdNotice != nil, "HD never reported a failure")
        let fellBack = env.session.activeEngineName
        #expect(fellBack.contains("HD fell back"), "after HD failed the badge must say so: \(fellBack)")
        #expect(!fellBack.contains("HD (Pocket)"), "Apple is speaking now: \(fellBack)")
        #expect(fellBack.contains(appleName), "the Apple voice is still named: \(fellBack)")
        env.session.stopAudio()
        await env.tearDown()
    }

    // The Apple path is unchanged: with HD switched off the badge is the Apple voice info and never says HD.
    @Test func theBadgeStaysTheAppleVoiceWhileAppleSpeaks() async throws {
        let env = try Env(installModels: true, enabled: false)
        try await env.loadAndPickBigChapter()
        env.session.play()
        #expect(env.session.playbackPhase == .synthesizing)
        #expect(!env.session.activeEngineName.contains("HD"))
        #expect(env.session.activeEngineName.contains("neural"))
        env.session.stopAudio()
        await env.tearDown()
    }
}

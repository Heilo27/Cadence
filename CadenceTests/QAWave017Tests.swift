import Testing
import Foundation
@testable import Cadence

private func waveDefaults() -> (UserDefaults, () -> Void) {
    let name = "cadence.qawave017.\(UUID().uuidString)"
    let d = UserDefaults(suiteName: name)!
    return (d, { d.removePersistentDomain(forName: name) })
}

@MainActor
private final class WaveNetwork: NetworkConditionMonitoring {
    var condition: NetworkCondition
    var onChange: (() -> Void)?
    init(_ c: NetworkCondition) { condition = c }
    func start() {}
    func change(to next: NetworkCondition) { condition = next; onChange?() }
}

@MainActor
private final class WaveStore: HDModelDownloading {
    var isInstalled = false
    var isDownloading = false
    private(set) var calls: [String] = []
    func startDownload() { calls.append("start"); isDownloading = true }
    func cancelDownload() { calls.append("cancel"); isDownloading = false }
    func pauseDownload() async { calls.append("pause"); isDownloading = false }
}

struct QAWave017DefaultMatrixTests {

    @Test func storedBoolsAndNumbersResolveToTheSwitchAndAnythingElseIsTheDefaultOn() {
        #expect(HDVoiceSettings.resolvedEnabled(nil) == true)
        #expect(HDVoiceSettings.resolvedEnabled(true) == true)
        #expect(HDVoiceSettings.resolvedEnabled(false) == false)
        #expect(HDVoiceSettings.resolvedEnabled(NSNumber(value: 0)) == false)
        #expect(HDVoiceSettings.resolvedEnabled(NSNumber(value: 1)) == true)
    }

    @Test func explicitOnStillLosesToAForegroundCrashAndStaysOffAfterRelaunch() {
        let (d, cleanup) = waveDefaults(); defer { cleanup() }
        HDVoiceSettings(defaults: d).isEnabled = true
        HDVoiceSettings(defaults: d).beginAttempt()
        #expect(HDVoiceSettings(defaults: d).recoverFromCrashIfNeeded() == true)
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.isEnabled == false)
        #expect(relaunch.autoDisabledReason?.contains("quit unexpectedly") == true)
        #expect(relaunch.recoverFromCrashIfNeeded() == false)
        #expect(relaunch.isEnabled == false)
    }

    @Test func explicitOffWithNoCrashNeverGainsAReasonAndNeverTurnsOn() {
        let (d, cleanup) = waveDefaults(); defer { cleanup() }
        HDVoiceSettings(defaults: d).isEnabled = false
        let relaunch = HDVoiceSettings(defaults: d)
        #expect(relaunch.recoverFromCrashIfNeeded() == false)
        #expect(relaunch.isEnabled == false)
        #expect(relaunch.autoDisabledReason == nil)
    }

    @Test func cellularOptInDefaultsOffAndSurvivesAFreshInstance() {
        let (d, cleanup) = waveDefaults(); defer { cleanup() }
        #expect(HDVoiceSettings(defaults: d).allowsCellularDownload == false)
        HDVoiceSettings(defaults: d).allowsCellularDownload = true
        #expect(HDVoiceSettings(defaults: d).allowsCellularDownload == true)
    }
}

struct QAWave017GateTests {

    @Test(arguments: [
        NetworkCondition(isReachable: false, isMetered: false),
        NetworkCondition(isReachable: false, isMetered: true),
    ])
    func anUnreachableNetworkWaitsWhateverTheCellularSetting(_ network: NetworkCondition) {
        #expect(HDDownloadGate.decide(enabled: true, installed: false, downloading: false, paused: false,
                                      network: network, allowsCellular: false) == .waiting)
        #expect(HDDownloadGate.decide(enabled: true, installed: false, downloading: false, paused: false,
                                      network: network, allowsCellular: true) == .waiting)
    }

    @Test func installedBeatsEveryOtherInputIncludingAGoodNetwork() {
        for network in [NetworkCondition.wifi, .cellular, .offline] {
            #expect(HDDownloadGate.decide(enabled: true, installed: true, downloading: false, paused: false,
                                          network: network, allowsCellular: true) == .idle)
        }
    }
}

@Suite(.serialized) @MainActor
struct QAWave017DownloaderTests {

    private struct Rig {
        let downloader: HDVoiceAutoDownloader
        let monitor: WaveNetwork
        let store: WaveStore
        let defaults: UserDefaults
        let cleanup: () -> Void
    }

    private func rig(_ net: NetworkCondition) -> Rig {
        let (d, cleanup) = waveDefaults()
        let store = WaveStore()
        let monitor = WaveNetwork(net)
        let downloader = HDVoiceAutoDownloader(store: store, settings: HDVoiceSettings(defaults: d), monitor: monitor)
        return Rig(downloader: downloader, monitor: monitor, store: store, defaults: d, cleanup: cleanup)
    }

    @Test func aFreshInstallOnWifiAsksTheStoreToStartExactlyOnceAndRepeatedEvaluatesDoNotRestartIt() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        r.downloader.evaluate()
        r.downloader.evaluate()
        r.monitor.change(to: .wifi)
        #expect(r.store.calls == ["start"])
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func aFreshInstallOnCellularWaitsAndTheStoreIsNeverAsked() {
        let r = rig(.cellular); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.store.calls == [])
        #expect(r.downloader.isWaitingForNetwork == true)
    }

    @Test func anInstalledModelIsNeverWaitingEvenOffline() {
        let r = rig(.offline); defer { r.cleanup() }
        r.store.isInstalled = true
        r.downloader.start()
        #expect(r.store.calls == [])
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func turningHDOffWhileWaitingClearsTheWaitingFlagAndNothingStarts() {
        let r = rig(.cellular); defer { r.cleanup() }
        r.downloader.start()
        #expect(r.downloader.isWaitingForNetwork == true)
        r.downloader.setHDEnabled(false)
        #expect(r.downloader.isWaitingForNetwork == false)
        r.monitor.change(to: .wifi)
        #expect(r.store.calls == [])
        #expect(HDVoiceSettings(defaults: r.defaults).isEnabled == false)
    }

    @Test func wifiToCellularToWifiPausesTheStoreOnceThenStartsItAgainOnce() async {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        r.monitor.change(to: .cellular)
        for _ in 0..<200 where r.store.calls != ["start", "pause"] { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(r.store.calls == ["start", "pause"])
        #expect(r.downloader.isWaitingForNetwork == true)
        r.monitor.change(to: .wifi)
        #expect(r.store.calls == ["start", "pause", "start"])
        #expect(r.downloader.isWaitingForNetwork == false)
    }

    @Test func cancellingHDOffMidDownloadCancelsTheStoreOnceAndWifiFlapsDoNotRestartIt() {
        let r = rig(.wifi); defer { r.cleanup() }
        r.downloader.start()
        r.downloader.setHDEnabled(false)
        r.monitor.change(to: .offline)
        r.monitor.change(to: .wifi)
        #expect(r.store.calls == ["start", "cancel"])
    }
}

struct QAWave017StoreInstallTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("qawave017-\(UUID().uuidString)")
    }

    private func writeAll(in root: URL, skipping skipped: String? = nil) throws {
        let fm = FileManager.default
        let languageRoot = HDVoiceModelStore.languageRoot(in: root)
        for model in HDVoiceModelStore.requiredModels where model != skipped {
            try fm.createDirectory(at: languageRoot.appendingPathComponent(model), withIntermediateDirectories: true)
        }
        let bin = languageRoot.appendingPathComponent("constants_bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for voice in HDVoiceSettings.allowedVoices where "\(voice).safetensors" != skipped {
            try Data([0]).write(to: bin.appendingPathComponent("\(voice).safetensors"))
        }
    }

    @Test @MainActor func appleKeepsNarratingUntilEveryModelAndEveryAllowedVoiceIsOnDisk() throws {
        let root = makeRoot(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == false)
        try writeAll(in: root)
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == true)
    }

    @Test @MainActor func oneMissingModelOrOneMissingVoiceKeepsTheStoreNotInstalled() throws {
        let missingModel = try #require(HDVoiceModelStore.requiredModels.sorted().first)
        let root1 = makeRoot(); defer { try? FileManager.default.removeItem(at: root1) }
        try writeAll(in: root1, skipping: missingModel)
        #expect(HDVoiceModelStore(rootDirectory: root1).isInstalled == false)

        let root2 = makeRoot(); defer { try? FileManager.default.removeItem(at: root2) }
        try writeAll(in: root2, skipping: "\(HDVoiceSettings.allowedVoices[0]).safetensors")
        #expect(HDVoiceModelStore(rootDirectory: root2).isInstalled == false)
    }

    @Test func onlyTheAllowlistedVoicesAreFetched() {
        let req = HDVoiceModelStore.requiredModels
        #expect(HDVoiceModelStore.shouldSkip(path: "english/constants_bin/caro_davy.safetensors", required: req) == false)
        #expect(HDVoiceModelStore.shouldSkip(path: "english/constants_bin/peter_yearsley.safetensors", required: req) == false)
        #expect(HDVoiceModelStore.shouldSkip(path: "english/constants_bin/some_other_voice.safetensors", required: req) == true)
        #expect(HDVoiceModelStore.shouldSkip(path: "english/constants/anything.npy", required: req) == true)
    }
}

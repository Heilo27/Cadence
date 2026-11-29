import Testing
import Foundation
@testable import Cadence

@MainActor
private final class QAStore: HDModelDownloading {
    var isInstalled = false
    var isDownloading = false
    private(set) var downloadStarts = 0
    func startDownload() { downloadStarts += 1; isDownloading = true }
    func cancelDownload() { isDownloading = false }
    func pauseDownload() async { isDownloading = false }
}

@MainActor
private final class QAMonitor: NetworkConditionMonitoring {
    var condition = NetworkCondition(isReachable: true, isMetered: false)
    var onChange: (() -> Void)?
    private(set) var startCount = 0
    func start() { startCount += 1 }
}

@Suite(.serialized) @MainActor
struct QATask022Tests {
    private func rig() -> (HDVoiceAutoDownloader, QAStore, QAMonitor, () -> Void) {
        let name = "cadence.qa022.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let store = QAStore()
        let monitor = QAMonitor()
        let downloader = HDVoiceAutoDownloader(store: store, settings: HDVoiceSettings(defaults: defaults), monitor: monitor)
        return (downloader, store, monitor, { defaults.removePersistentDomain(forName: name) })
    }

    @Test(arguments: ["", "0", "true", "YES", "01", "1 ", "11"])
    func onlyTheExactFlagValueMarksAUITestLaunch(value: String) {
        let env = ["CADENCE_UI_TEST": value]
        #expect(!AppEnvironment.isUITestLaunch(environment: env))
        #expect(!AppEnvironment.isRunningTests(environment: env))
        let (downloader, store, monitor, cleanup) = rig(); defer { cleanup() }
        downloader.startAtAppLaunch(environment: env)
        #expect(store.downloadStarts == 1)
        #expect(monitor.startCount == 1)
    }

    @Test func theLaunchFlagIsTheLiteralTheUITestTargetSets() {
        #expect(UITestLaunch.key == "CADENCE_UI_TEST")
        #expect(UITestLaunch.value == "1")
    }

    @Test func aRealLaunchWithUnrelatedEnvironmentStartsTheDownloadExactlyOnce() {
        let env = ["HOME": "/tmp", "PATH": "/usr/bin", "XCTestBundlePath": "/tmp/x", "CADENCE_UI_TESTS": "1"]
        #expect(!AppEnvironment.isRunningTests(environment: env))
        let (downloader, store, monitor, cleanup) = rig(); defer { cleanup() }
        downloader.startAtAppLaunch(environment: env)
        downloader.startAtAppLaunch(environment: env)
        #expect(store.downloadStarts == 1)
        #expect(monitor.startCount == 1)
    }

    @Test func aSuppressedLaunchDoesNotBlockALaterRealLaunchOnAnotherInstance() {
        let (suppressed, suppressedStore, _, cleanupA) = rig(); defer { cleanupA() }
        let (real, realStore, _, cleanupB) = rig(); defer { cleanupB() }
        suppressed.startAtAppLaunch(environment: ["CADENCE_UI_TEST": "1"])
        real.startAtAppLaunch(environment: [:])
        #expect(suppressedStore.downloadStarts == 0)
        #expect(realStore.downloadStarts == 1)
    }

    @Test func aSuppressedUITestLaunchStaysInertWhenHDIsToggledByTheUser() {
        let (downloader, store, monitor, cleanup) = rig(); defer { cleanup() }
        downloader.startAtAppLaunch(environment: ["CADENCE_UI_TEST": "1"])
        downloader.setHDEnabled(false)
        downloader.setHDEnabled(true)
        #expect(store.downloadStarts == 0)
        #expect(monitor.startCount == 0)
    }

    @Test func theUITestHostDoesNotSkipTheSeedOrTheProsodyPassGuards() {
        let ui = ["CADENCE_UI_TEST": "1"]
        #expect(!AppEnvironment.isUnitTestHost(environment: ui))
        #expect(!AppEnvironment.isUnitTestHost(environment: [:]))
        #expect(AppEnvironment.isUnitTestHost(environment: ["XCTestConfigurationFilePath": ""]))
    }

    @Test func noHDVoiceFolderExistsInTheTestHostContainer() {
        let root = HDVoiceModelStore.defaultRoot
        #expect(root.lastPathComponent == "HDVoice")
        #expect(!FileManager.default.fileExists(atPath: root.path), "polluted: \(root.path)")
    }
}

import Testing
import Foundation
@testable import Cadence

@MainActor
private final class StubMonitor: NetworkConditionMonitoring {
    var condition = NetworkCondition(isReachable: true, isMetered: false)
    var onChange: (() -> Void)?
    private(set) var startCount = 0
    func start() { startCount += 1 }
}

@MainActor
private final class StubStore: HDModelDownloading {
    var isInstalled = false
    var isDownloading = false
    private(set) var downloadStarts = 0
    func startDownload() { downloadStarts += 1; isDownloading = true }
    func cancelDownload() { isDownloading = false }
    func pauseDownload() async { isDownloading = false }
}

@Suite(.serialized) @MainActor
struct UITestLaunchTests {
    private let uiTestEnvironment = [UITestLaunch.key: UITestLaunch.value]
    private let unitTestEnvironment = ["XCTestConfigurationFilePath": "/tmp/x.xctestconfiguration"]

    private func makeRig() -> (downloader: HDVoiceAutoDownloader, store: StubStore, monitor: StubMonitor, cleanup: () -> Void) {
        let name = "cadence.uitest.launch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let store = StubStore()
        let monitor = StubMonitor()
        let downloader = HDVoiceAutoDownloader(store: store, settings: HDVoiceSettings(defaults: defaults),
                                               monitor: monitor)
        return (downloader, store, monitor, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func uiTestLaunchNeverStartsTheDownloader() {
        let rig = makeRig(); defer { rig.cleanup() }
        rig.downloader.startAtAppLaunch(environment: uiTestEnvironment)
        #expect(rig.store.downloadStarts == 0)
        #expect(rig.monitor.startCount == 0)
    }

    @Test func unitTestHostNeverStartsTheDownloader() {
        let rig = makeRig(); defer { rig.cleanup() }
        rig.downloader.startAtAppLaunch(environment: unitTestEnvironment)
        #expect(rig.store.downloadStarts == 0)
        #expect(rig.monitor.startCount == 0)
    }

    @Test func normalLaunchStartsTheDownloader() {
        let rig = makeRig(); defer { rig.cleanup() }
        rig.downloader.startAtAppLaunch(environment: [:])
        #expect(rig.store.downloadStarts == 1)
        #expect(rig.monitor.startCount == 1)
    }

    @Test func isRunningTestsIsTrueForUnitTestAndUITestLaunchesOnly() {
        #expect(AppEnvironment.isRunningTests(environment: unitTestEnvironment))
        #expect(AppEnvironment.isRunningTests(environment: uiTestEnvironment))
        #expect(!AppEnvironment.isRunningTests(environment: [:]))
        #expect(!AppEnvironment.isRunningTests(environment: [UITestLaunch.key: "0"]))
    }

    @Test func uiTestLaunchIsNotAUnitTestHost() {
        #expect(AppEnvironment.isUITestLaunch(environment: uiTestEnvironment))
        #expect(!AppEnvironment.isUnitTestHost(environment: uiTestEnvironment))
        #expect(AppEnvironment.isUnitTestHost(environment: unitTestEnvironment))
        #expect(!AppEnvironment.isUITestLaunch(environment: unitTestEnvironment))
    }
}

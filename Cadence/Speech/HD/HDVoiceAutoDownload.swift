import Foundation
import Network
import Observation

/// What the network looks like right now, reduced to what the download gate needs.
struct NetworkCondition: Equatable, Sendable {
    var isReachable: Bool
    /// Cellular, a personal hotspot, or Low Data Mode: anywhere a 400 MB download costs the user.
    var isMetered: Bool

    static let offline = NetworkCondition(isReachable: false, isMetered: false)
    static let wifi = NetworkCondition(isReachable: true, isMetered: false)
    static let cellular = NetworkCondition(isReachable: true, isMetered: true)

    init(isReachable: Bool, isMetered: Bool) {
        self.isReachable = isReachable
        self.isMetered = isMetered
    }

    init(path: NWPath) {
        self.init(isReachable: path.status == .satisfied,
                  isMetered: path.isExpensive || path.isConstrained)
    }
}

/// The rule for when the HD model may download by itself. Pure, so the whole matrix is testable.
enum HDDownloadGate {
    enum Decision: Equatable {
        /// Nothing to do: HD is off, the model is there or arriving, or the user stopped it.
        case idle
        /// Wanted, but not on an unmetered connection (and cellular not allowed). Try again when the network changes.
        case waiting
        case start
    }

    static func decide(enabled: Bool, installed: Bool, downloading: Bool, paused: Bool,
                       network: NetworkCondition, allowsCellular: Bool) -> Decision {
        guard enabled, !installed, !downloading, !paused else { return .idle }
        return networkSuits(network, allowsCellular: allowsCellular) ? .start : .waiting
    }

    /// Whether a download may run on this connection without the user asking for it: reachable, and
    /// unmetered unless the user allowed cellular. Starting and continuing a download share this rule.
    static func networkSuits(_ network: NetworkCondition, allowsCellular: Bool) -> Bool {
        network.isReachable && (!network.isMetered || allowsCellular)
    }
}

/// What the automatic downloader needs from the model store. `HDVoiceModelStore` is the one real
/// implementation; the protocol lets tests run a download without the network.
@MainActor
protocol HDModelDownloading: AnyObject {
    var isInstalled: Bool { get }
    var isDownloading: Bool { get }
    func startDownload()
    func cancelDownload()
    /// Stops a running download and returns once it has stopped. Partial files are kept, so a later
    /// `startDownload()` resumes where this one left off.
    func pauseDownload() async
}

/// Source of `NetworkCondition`, behind a protocol so tests can drive it.
@MainActor
protocol NetworkConditionMonitoring: AnyObject {
    var condition: NetworkCondition { get }
    /// Called on the main actor whenever the condition changes.
    var onChange: (() -> Void)? { get set }
    func start()
}

@MainActor
final class PathNetworkMonitor: NetworkConditionMonitoring {
    private(set) var condition: NetworkCondition = .offline
    var onChange: (() -> Void)?
    private let monitor = NWPathMonitor()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let next = NetworkCondition(path: path)
            Task { @MainActor in
                guard let self, self.condition != next else { return }
                self.condition = next
                self.onChange?()
            }
        }
        monitor.start(queue: DispatchQueue(label: "cadence.hd.network"))
    }
}

/// Downloads the HD model on its own once HD is on and the model is missing, on an unmetered
/// connection unless the user allowed cellular. Resumable because `ModelHub` resumes partial files.
/// Re-evaluated whenever the network changes or the HD switch flips; a failed download waits for the
/// next of those (or the user) rather than retrying in a loop.
///
/// A download it started follows the same network rule for as long as it runs: when the connection
/// stops suiting (Wi-Fi drops to cellular, or goes away) the download is paused, and it resumes when
/// the network suits again. A download the user started with the Download button runs on any
/// connection, because they asked for it.
///
/// Inert until `start()` (called once by the app), so tests and previews never touch the network.
@MainActor
@Observable
final class HDVoiceAutoDownloader {
    static let shared = HDVoiceAutoDownloader(store: HDVoiceModelStore.shared)

    /// HD is wanted and the model is missing, but the network is not suitable yet.
    private(set) var isWaitingForNetwork = false

    @ObservationIgnored private let store: any HDModelDownloading
    @ObservationIgnored private let settings: HDVoiceSettings
    @ObservationIgnored private let monitor: NetworkConditionMonitoring
    @ObservationIgnored private let startDownload: @MainActor () -> Void
    @ObservationIgnored private var isStarted = false
    /// The download that is running (or last ran) was asked for by the user, so the network rule does not pause it.
    @ObservationIgnored private var isUserForced = false
    @ObservationIgnored private var pauseTask: Task<Void, Never>?

    init(store: any HDModelDownloading,
         settings: HDVoiceSettings = HDVoiceSettings(),
         monitor: NetworkConditionMonitoring = PathNetworkMonitor(),
         startDownload: (@MainActor () -> Void)? = nil) {
        self.store = store
        self.settings = settings
        self.monitor = monitor
        self.startDownload = startDownload ?? { [store] in store.startDownload() }
    }

    func startAtAppLaunch(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard !AppEnvironment.isRunningTests(environment: environment) else { return }
        start()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        monitor.onChange = { [weak self] in self?.evaluate() }
        monitor.start()
        evaluate()
    }

    /// Cheap and idempotent: call whenever something the gate reads may have changed.
    func evaluate() {
        guard isStarted else { return }
        if store.isDownloading {
            if !isUserForced,
               !HDDownloadGate.networkSuits(monitor.condition, allowsCellular: settings.allowsCellularDownload) {
                pauseForNetwork()
            }
            return
        }
        let decision = HDDownloadGate.decide(
            enabled: settings.isEnabled, installed: store.isInstalled, downloading: store.isDownloading,
            paused: settings.isAutoDownloadPaused, network: monitor.condition,
            allowsCellular: settings.allowsCellularDownload)
        isWaitingForNetwork = decision == .waiting
        guard decision == .start else { return }
        NarrationTrace.shared.record("hd auto-download start")
        isUserForced = false
        // Not re-evaluated when the download ends: a failure must not retry in a tight loop.
        // The next network change, or the user, starts it again.
        startDownload()
    }

    /// Stops the running download because the connection no longer suits it, then re-evaluates: the
    /// network may have come back while it stopped, in which case it resumes straight away.
    private func pauseForNetwork() {
        NarrationTrace.shared.record("hd auto-download paused: network no longer suits")
        isWaitingForNetwork = true
        guard pauseTask == nil else { return }
        pauseTask = Task { [weak self] in
            guard let store = self?.store else { return }
            await store.pauseDownload()
            self?.pauseTask = nil
            self?.evaluate()
        }
    }

    /// The one way the HD switch is flipped. Both toggles (the reader's settings sheet and the
    /// library's settings screen) come through here: it writes the switch, which also clears stale
    /// notices, stops a download nobody is waiting for when HD goes off, and starts one when HD goes
    /// on and the model is missing.
    func setHDEnabled(_ enabled: Bool) {
        settings.isEnabled = enabled
        if !enabled, store.isDownloading { store.cancelDownload() }
        evaluate()
    }

    /// The user tapped Download or Try again: go now, whatever the connection.
    func userStartedDownload() {
        isUserForced = true
        settings.isAutoDownloadPaused = false
        isWaitingForNetwork = false
        store.startDownload()
    }

    /// The user cancelled: stay stopped until they start it again (or flip HD off and on).
    func userCancelledDownload() {
        isUserForced = false
        settings.isAutoDownloadPaused = true
        isWaitingForNetwork = false
        store.cancelDownload()
    }
}

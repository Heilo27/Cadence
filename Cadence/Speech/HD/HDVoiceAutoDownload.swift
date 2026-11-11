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
        guard network.isReachable else { return .waiting }
        if network.isMetered && !allowsCellular { return .waiting }
        return .start
    }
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
/// Inert until `start()` (called once by the app), so tests and previews never touch the network.
@MainActor
@Observable
final class HDVoiceAutoDownloader {
    static let shared = HDVoiceAutoDownloader(store: .shared)

    /// HD is wanted and the model is missing, but the network is not suitable yet.
    private(set) var isWaitingForNetwork = false

    @ObservationIgnored private let store: HDVoiceModelStore
    @ObservationIgnored private let settings: HDVoiceSettings
    @ObservationIgnored private let monitor: NetworkConditionMonitoring
    @ObservationIgnored private let startDownload: @MainActor () -> Void
    @ObservationIgnored private var isStarted = false

    init(store: HDVoiceModelStore,
         settings: HDVoiceSettings = HDVoiceSettings(),
         monitor: NetworkConditionMonitoring = PathNetworkMonitor(),
         startDownload: (@MainActor () -> Void)? = nil) {
        self.store = store
        self.settings = settings
        self.monitor = monitor
        self.startDownload = startDownload ?? { [store] in store.startDownload() }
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
        let decision = HDDownloadGate.decide(
            enabled: settings.isEnabled, installed: store.isInstalled, downloading: store.isDownloading,
            paused: settings.isAutoDownloadPaused, network: monitor.condition,
            allowsCellular: settings.allowsCellularDownload)
        isWaitingForNetwork = decision == .waiting
        guard decision == .start else { return }
        NarrationTrace.shared.record("hd auto-download start")
        // Not re-evaluated when the download ends: a failure must not retry in a tight loop.
        // The next network change, or the user, starts it again.
        startDownload()
    }

    /// The user tapped Download or Try again: go now, whatever the connection.
    func userStartedDownload() {
        settings.isAutoDownloadPaused = false
        isWaitingForNetwork = false
        store.startDownload()
    }

    /// The user cancelled: stay stopped until they start it again (or flip HD off and on).
    func userCancelledDownload() {
        settings.isAutoDownloadPaused = true
        isWaitingForNetwork = false
        store.cancelDownload()
    }
}

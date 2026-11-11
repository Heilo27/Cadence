import Foundation
import Observation
import FluidAudio

/// Owns the HD Voice model files on disk: download, install check, delete.
///
/// Files live in Application Support/HDVoice and are excluded from iCloud/device
/// backup (they are re-downloadable and about 400 MB). Downloads start only from
/// `HDVoiceAutoDownloader` (HD on, model missing, Wi-Fi) or the user's Download
/// button, and the network is only open for the duration of `download()`:
/// `ModelHub.offlineMode` is turned off for that call and back on afterwards, so a
/// missing file at synthesis time fails (and falls back) instead of silently
/// downloading mid-read.
///
/// One instance (`shared`) serves the app, so a download that finishes while a
/// book is open is seen by that reader and by the settings sheet alike.
@MainActor
@Observable
final class HDVoiceModelStore: HDModelDownloading {

    static let shared = HDVoiceModelStore()

    enum State: Equatable {
        case notInstalled
        case downloading(fraction: Double)
        case installed
        /// The cause only. The "Download failed:" lead-in is added once, by `failureMessage`.
        case failed(String)

        /// What the UI shows for a failed download: the one place the lead-in is written.
        var failureMessage: String? {
            if case .failed(let cause) = self { return "Download failed: \(cause)" }
            return nil
        }
    }

    private(set) var state: State = .notInstalled

    /// Application Support/HDVoice. FluidAudio is pointed here (`directory:`).
    let rootDirectory: URL

    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    var isInstalled: Bool { state == .installed }
    var isDownloading: Bool { if case .downloading = state { return true } else { return false } }

    init(rootDirectory: URL? = nil) {
        self.rootDirectory = rootDirectory ?? Self.defaultRoot
        refresh()
    }

    static var defaultRoot: URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("HDVoice", isDirectory: true)
    }

    // MARK: Layout (FluidAudio's own cache layout under `rootDirectory`)

    nonisolated static let precision: PocketTtsPrecision = .fp16
    nonisolated static let placement: PocketTtsModelPlacement = .gpu
    nonisolated static let language: PocketTtsLanguage = .english

    nonisolated static func repoDirectory(in root: URL) -> URL {
        root.appendingPathComponent(PocketTtsConstants.defaultModelsSubdirectory, isDirectory: true)
            .appendingPathComponent(Repo.pocketTts.folderName, isDirectory: true)
    }

    nonisolated static func languageRoot(in root: URL) -> URL {
        repoDirectory(in: root).appendingPathComponent(language.repoSubdirectory, isDirectory: true)
    }

    nonisolated static var requiredModels: Set<String> {
        ModelNames.PocketTTS.requiredModels(precision: precision, placement: placement)
    }

    // MARK: Install state

    /// Re-derives `.installed` / `.notInstalled` from disk. Leaves an active download alone.
    func refresh() {
        guard !isDownloading else { return }
        state = Self.hasAllFiles(in: rootDirectory) ? .installed : .notInstalled
    }

    nonisolated static func hasAllFiles(in root: URL) -> Bool {
        let fm = FileManager.default
        let languageRoot = languageRoot(in: root)
        let models = requiredModels.allSatisfy { fm.fileExists(atPath: languageRoot.appendingPathComponent($0).path) }
        let voices = HDVoiceSettings.allowedVoices.allSatisfy {
            fm.fileExists(atPath: languageRoot
                .appendingPathComponent(ModelNames.PocketTTS.constantsBinDir)
                .appendingPathComponent("\($0).safetensors").path)
        }
        return models && voices
    }

    // MARK: Download

    /// Starts a download if none is running. Observe `state` for progress.
    func startDownload() {
        guard downloadTask == nil, !isInstalled else { return }
        downloadTask = Task { [weak self] in
            await self?.download()
            self?.downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// Cancels the download and waits for it to wind down. Cancelling is a pause, not a loss:
    /// `ModelHub` keeps the partial files and resumes them on the next `startDownload()`.
    func pauseDownload() async {
        guard let task = downloadTask else { return }
        task.cancel()
        await task.value
    }

    func download() async {
        guard !isDownloading else { return }
        state = .downloading(fraction: 0)
        let root = rootDirectory
        do {
            try Self.prepareRoot(root)
            ModelHub.offlineMode = false
            defer { ModelHub.offlineMode = true }
            let required = Self.requiredModels
            try await ModelHub.download(
                .pocketTts,
                subdirectory: Self.language.repoSubdirectory,
                to: Self.repoDirectory(in: root),
                progressHandler: { [weak self] progress in
                    let fraction = min(max(progress.fractionCompleted, 0), 1)
                    Task { @MainActor in
                        guard let self, self.isDownloading else { return }
                        self.state = .downloading(fraction: fraction)
                    }
                },
                shouldSkip: { Self.shouldSkip(path: $0, required: required) }
            )
            try Task.checkCancellation()
            guard Self.hasAllFiles(in: root) else {
                state = .failed("The download finished but some files are missing. Try again.")
                return
            }
            state = .installed
        } catch is CancellationError {
            state = Self.hasAllFiles(in: root) ? .installed : .notInstalled
        } catch {
            // A cancelled transfer can surface as a URL error rather than `CancellationError`;
            // either way it is a pause or a user cancel, not a failure to show.
            if Task.isCancelled {
                state = Self.hasAllFiles(in: root) ? .installed : .notInstalled
                return
            }
            state = .failed(error.localizedDescription)
        }
    }

    // MARK: Delete

    /// Removes every downloaded file. Callers should make sure the HD engine is not
    /// mid-read (the session drops back to the standard voice when HD is off).
    func delete() {
        downloadTask?.cancel()
        downloadTask = nil
        try? FileManager.default.removeItem(at: rootDirectory)
        state = .notInstalled
    }

    // MARK: Helpers

    private static func prepareRoot(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// Which remote paths NOT to download. FluidAudio's own filter is internal, so
    /// this mirrors it (see PocketTtsResourceDownloader.shouldSkipAsset in 0.18.0)
    /// and adds one rule: only the two CC0 voices on our allowlist come over.
    nonisolated static func shouldSkip(path: String, required: Set<String>) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        let basename = components.last ?? path
        if basename == ".DS_Store" || basename == "verify.wav" { return true }
        if basename.hasSuffix(".mlpackage") || path.contains(".mlpackage/") { return true }
        if let bundle = components.first(where: { $0.hasSuffix(".mlmodelc") }), !required.contains(bundle) {
            return true
        }
        // "constants/" holds .npy/.npz intermediates; "constants_bin/" is what loads.
        if components.contains("constants") { return true }
        if basename.hasSuffix(".safetensors") {
            let voice = String(basename.dropLast(".safetensors".count))
            return !HDVoiceSettings.allowedVoices.contains(voice)
        }
        return false
    }
}

import Testing
import Foundation
import FluidAudio
@testable import Cadence

/// Install detection, delete, and the voice allowlist on disk. Uses a throwaway root, never
/// the app's real Application Support/HDVoice.
@MainActor
struct HDVoiceModelStoreTests {

    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("hd-store-\(UUID().uuidString)", isDirectory: true)
    }

    private func install(into root: URL, voices: [String] = HDVoiceSettings.allowedVoices,
                         skipModel: String? = nil) throws {
        let fm = FileManager.default
        let lang = HDVoiceModelStore.languageRoot(in: root)
        for m in HDVoiceModelStore.requiredModels where m != skipModel {
            try fm.createDirectory(at: lang.appendingPathComponent(m), withIntermediateDirectories: true)
        }
        let bin = lang.appendingPathComponent(ModelNames.PocketTTS.constantsBinDir)
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for v in voices { try Data([1]).write(to: bin.appendingPathComponent("\(v).safetensors")) }
    }

    @Test func emptyRootIsNotInstalled() {
        let root = tempRoot()
        let store = HDVoiceModelStore(rootDirectory: root)
        #expect(store.state == .notInstalled)
        #expect(store.isInstalled == false)
        #expect(HDVoiceModelStore.hasAllFiles(in: root) == false)
    }

    @Test func fullLayoutIsInstalledAndSurvivesAFreshStore() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try install(into: root)
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled)       // fresh instance reads disk
    }

    @Test func missingAnyOneRequiredModelIsNotInstalled() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let one = try #require(HDVoiceModelStore.requiredModels.sorted().first)
        try install(into: root, skipModel: one)
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == false)
    }

    @Test func missingEitherAllowedVoiceIsNotInstalled() throws {
        for kept in HDVoiceSettings.allowedVoices {
            let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
            try install(into: root, voices: [kept])
            #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == false, "only \(kept) present")
        }
    }

    @Test func restrictedVoicesAloneNeverCountAsInstalled() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        try install(into: root, voices: ["cosette", "jean"])
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == false)
    }

    @Test func refreshPicksUpFilesAppearingLater() throws {
        let root = tempRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let store = HDVoiceModelStore(rootDirectory: root)
        #expect(store.isInstalled == false)
        try install(into: root)
        store.refresh()
        #expect(store.isInstalled)
    }

    @Test func deleteRemovesEverythingAndLeavesSiblingsAlone() throws {
        let parent = tempRoot(); defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("HDVoice", isDirectory: true)
        let sibling = parent.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data([1]).write(to: sibling.appendingPathComponent("keep.txt"))
        try install(into: root)
        let store = HDVoiceModelStore(rootDirectory: root)
        #expect(store.isInstalled)

        store.delete()

        #expect(store.state == .notInstalled)
        #expect(FileManager.default.fileExists(atPath: root.path) == false)
        #expect(FileManager.default.fileExists(atPath: sibling.appendingPathComponent("keep.txt").path))
        #expect(HDVoiceModelStore(rootDirectory: root).isInstalled == false)   // fresh instance agrees
    }

    @Test func deleteOnAnEmptyStoreIsHarmless() {
        let store = HDVoiceModelStore(rootDirectory: tempRoot())
        store.delete()
        #expect(store.state == .notInstalled)
    }
}

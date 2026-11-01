import Testing
import Foundation
import SwiftData
@testable import Cadence

/// C1: a store that will not open must never crash the app and never lose the user's data.
/// The failure is injected: `makeContainer` throws while a "corrupt" file sits at the store URL.
struct PersistentStoreTests {

    private struct Boom: Error {}

    private final class Sandbox {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true)
        var storeURL: URL { root.appendingPathComponent("default.store") }
        var backupRoot: URL { root.appendingPathComponent("Store Backups", isDirectory: true) }
        let schema = Schema([Book.self, ReadingProgress.self, Bookmark.self])
        var configuration: ModelConfiguration { ModelConfiguration(schema: schema, url: storeURL) }

        /// Isolated defaults so the sound-file failure counter never leaks between tests.
        let suiteName = "store-tests-\(UUID().uuidString)"
        var defaults: UserDefaults { UserDefaults(suiteName: suiteName) ?? .standard }

        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        deinit {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suiteName)
        }

        /// Writes recognisable bytes to the store, -wal, -shm and the SUPPORT folder.
        @discardableResult
        func plantOldStore() throws -> [String: Data] {
            var written: [String: Data] = [:]
            for suffix in ["", "-wal", "-shm"] {
                let name = "default.store" + suffix
                let data = Data("old-\(name)-\(UUID().uuidString)".utf8)
                try data.write(to: root.appendingPathComponent(name))
                written[name] = data
            }
            let support = root.appendingPathComponent(".default.store_SUPPORT", isDirectory: true)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let inner = Data("support-bytes".utf8)
            try inner.write(to: support.appendingPathComponent("blob"))
            written[".default.store_SUPPORT/blob"] = inner
            return written
        }

        /// Fails whenever a file sits at the store URL (a "corrupt store"); opens real containers otherwise.
        /// The injected error is a real corruption code, so it classifies as `.real` when unlocked.
        func corruptStoreMaker() -> PersistentStore.MakeContainer {
            let url = storeURL
            return { schema, config in
                if config.url.path == url.path, FileManager.default.fileExists(atPath: url.path) {
                    throw NSError(domain: "NSSQLiteErrorDomain", code: 11)
                }
                return try ModelContainer(for: schema, configurations: config)
            }
        }
    }

    @Test func healthyStoreOpensWithNoNotice() throws {
        let box = try Sandbox()
        let opened = try PersistentStore.open(schema: box.schema, configuration: box.configuration,
                                              backupRoot: box.backupRoot).get()
        #expect(opened.notice == nil)
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path))
    }

    /// Red if: the old files are deleted, left in place, altered, or no fresh store opens.
    @Test func failedOpenMovesTheOldStoreAsideByteForByteAndOpensAFreshOne() throws {
        let box = try Sandbox()
        let old = try box.plantOldStore()
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let opened = try PersistentStore.open(schema: box.schema, configuration: box.configuration,
                                              backupRoot: box.backupRoot, now: date,
                                              makeContainer: box.corruptStoreMaker(), protectedDataAvailable: { true }).get()

        guard case .movedAside(let backup)? = opened.notice?.kind else {
            Issue.record("expected a movedAside notice, got \(String(describing: opened.notice))"); return
        }
        #expect(backup.deletingLastPathComponent().path == box.backupRoot.path)
        for (relative, bytes) in old {
            #expect(try Data(contentsOf: backup.appendingPathComponent(relative)) == bytes, "\(relative) must survive intact")
        }
        // The fresh store replaced them at the original location (not the old bytes).
        let fresh = try? Data(contentsOf: box.storeURL)
        #expect(fresh != old["default.store"])
        #expect(!FileManager.default.fileExists(atPath: box.storeURL.path + "-wal") ||
                (try? Data(contentsOf: URL(fileURLWithPath: box.storeURL.path + "-wal"))) != old["default.store-wal"])
        // The fresh container is usable.
        let context = ModelContext(opened.container)
        context.insert(Book(title: "New", author: "A", storedFilename: "x.epub"))
        try context.save()
        // The notice tells the user where the data went.
        let message = try #require(opened.notice?.message)
        #expect(message.contains(backup.lastPathComponent))
        #expect(message.contains("not deleted"))
    }

    // MARK: Transient failures never move the store

    private static func assertUntouched(_ box: Sandbox, _ old: [String: Data]) throws {
        for (relative, bytes) in old {
            #expect(try Data(contentsOf: box.root.appendingPathComponent(relative)) == bytes, "\(relative) must not be touched")
        }
        #expect(!FileManager.default.fileExists(atPath: box.backupRoot.path), "no backup folder may be created")
    }

    /// Red if: a locked device (protected data unavailable) moves the store, even for an error that
    /// would otherwise count as corruption.
    @Test func protectedDataUnavailableNeverMovesTheStore() throws {
        let box = try Sandbox()
        let old = try box.plantOldStore()
        let corruptCode = NSError(domain: NSCocoaErrorDomain, code: 134110)   // would be "real" if the device were unlocked
        let storePath = box.storeURL.path
        let opened = try PersistentStore.open(
            schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
            makeContainer: { schema, config in
                if config.url.path == storePath { throw corruptCode }
                return try ModelContainer(for: schema, configurations: config)
            },
            protectedDataAvailable: { false }).get()
        #expect(opened.notice?.kind == .deferred)
        #expect(opened.notice?.isRecovery == false)
        try Self.assertUntouched(box, old)
    }

    /// Red if: an unreadable-for-now error (locked file, permission, busy, unrecognised) moves the store.
    @Test func aTransientErrorWithUnlockedDeviceNeverMovesTheStore() throws {
        let box = try Sandbox()
        let old = try box.plantOldStore()
        let busy = NSError(domain: "NSSQLiteErrorDomain", code: 5)
        let permission = NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoPermissionError)
        let storePath = box.storeURL.path
        for error in [busy, permission, Boom() as Error] {
            let opened = try PersistentStore.open(
                schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
                makeContainer: { schema, config in
                    if config.url.path == storePath { throw error }
                    return try ModelContainer(for: schema, configurations: config)
                },
                protectedDataAvailable: { true }, probe: { _ in .unreadable }, defaults: box.defaults).get()
            #expect(opened.notice?.kind == .deferred)
            try Self.assertUntouched(box, old)
        }
    }

    @Test func classificationCoversCorruptionSchemaAndNestedErrors() {
        func kind(_ e: Error, unlocked: Bool = true, file: PersistentStore.FileState = .unreadable, sound: Int = 0) -> PersistentStore.FailureKind {
            PersistentStore.classify(e, protectedDataAvailable: unlocked, fileState: file, soundFailures: sound)
        }
        for code in [134100, 134110, 134130, 134140] {
            #expect(kind(NSError(domain: NSCocoaErrorDomain, code: code)) == .real)
        }
        let corrupt = NSError(domain: "NSSQLiteErrorDomain", code: 11)
        #expect(kind(corrupt) == .real)
        let wrapped = NSError(domain: "SwiftData.Wrapper", code: 1, userInfo: [NSUnderlyingErrorKey: corrupt])
        #expect(kind(wrapped) == .real)
        let viaKey = NSError(domain: NSCocoaErrorDomain, code: 134030, userInfo: ["NSSQLiteErrorDomain": 26])
        #expect(kind(viaKey) == .real)
        #expect(kind(corrupt, unlocked: false) == .transient)
        // A lock anywhere in the chain beats corruption elsewhere: wait.
        let busyAndCorrupt = NSError(domain: "X", code: 1, userInfo: ["NSDetailedErrors": [corrupt, NSError(domain: "NSSQLiteErrorDomain", code: 5)]])
        #expect(kind(busyAndCorrupt) == .transient)
    }

    /// An error with no recognisable code is judged by the store file itself.
    @Test func anUnrecognisedErrorIsJudgedByTheFile() {
        func kind(_ file: PersistentStore.FileState, sound: Int = 0, unlocked: Bool = true) -> PersistentStore.FailureKind {
            PersistentStore.classify(Boom(), protectedDataAvailable: unlocked, fileState: file, soundFailures: sound)
        }
        #expect(kind(.corrupt) == .real)
        #expect(kind(.missing) == .transient)
        #expect(kind(.unreadable) == .transient)
        #expect(kind(.sound, sound: 1) == .transient)
        #expect(kind(.sound, sound: PersistentStore.soundFailureThreshold) == .real)   // schema/migration: it will never open
        #expect(kind(.corrupt, unlocked: false) == .transient)
    }

    /// A healthy file that keeps failing is a schema problem: transient for the first launches, then moved aside.
    @Test func aSoundFileThatKeepsFailingIsMovedAsideOnlyAfterRepeatedLaunches() throws {
        let box = try Sandbox()
        let old = try box.plantOldStore()
        let defaults = box.defaults
        let storePath = box.storeURL.path
        let fail: PersistentStore.MakeContainer = { schema, config in
            // Fails while the old files are in place (a schema problem); a fresh store opens once they are moved.
            if config.url.path == storePath, FileManager.default.fileExists(atPath: storePath) { throw Boom() }
            return try ModelContainer(for: schema, configurations: config)
        }
        for launch in 1..<PersistentStore.soundFailureThreshold {
            let opened = try PersistentStore.open(schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
                                                  makeContainer: fail, protectedDataAvailable: { true },
                                                  probe: { _ in .sound }, defaults: defaults).get()
            #expect(opened.notice?.kind == .deferred, "launch \(launch) must not move the store")
            try Self.assertUntouched(box, old)
        }
        let last = try PersistentStore.open(schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
                                            makeContainer: fail, protectedDataAvailable: { true },
                                            probe: { _ in .sound }, defaults: defaults).get()
        guard case .movedAside? = last.notice?.kind else { Issue.record("expected movedAside, got \(String(describing: last.notice))"); return }
    }

    /// The probe reads real files: garbage and missing and healthy are told apart, and probing never modifies.
    @Test func probeTellsGarbageFromHealthyFromMissing() throws {
        let box = try Sandbox()
        #expect(PersistentStore.probeStoreFile(at: box.storeURL) == .missing)
        let garbage = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        try garbage.write(to: box.storeURL)
        #expect(PersistentStore.probeStoreFile(at: box.storeURL) == .corrupt)
        #expect(try Data(contentsOf: box.storeURL) == garbage)
        try FileManager.default.removeItem(at: box.storeURL)
        _ = try ModelContainer(for: box.schema, configurations: box.configuration)
        #expect(PersistentStore.probeStoreFile(at: box.storeURL) == .sound)
        let old = try box.plantOldStore()
        _ = PersistentStore.probeStoreFile(at: box.storeURL)
        try Self.assertUntouched(box, old)   // probing leaves the store, -wal, -shm and SUPPORT exactly as they were
    }

    /// The real SwiftData error for a garbage file must be recognised as corruption (not just injected ones).
    @Test func aGenuinelyCorruptStoreFileIsMovedAside() throws {
        let box = try Sandbox()
        let garbage = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        try garbage.write(to: box.storeURL)
        let opened = try PersistentStore.open(schema: box.schema, configuration: box.configuration,
                                              backupRoot: box.backupRoot, protectedDataAvailable: { true }, defaults: box.defaults).get()
        guard case .movedAside(let backup)? = opened.notice?.kind else {
            Issue.record("a garbage store file must be moved aside, got \(String(describing: opened.notice))"); return
        }
        #expect(try Data(contentsOf: backup.appendingPathComponent("default.store")) == garbage)
    }

    @Test func twoRecoveriesInTheSameSecondDoNotCollide() throws {
        let box = try Sandbox()
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        try box.plantOldStore()
        let first = try PersistentStore.open(schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
                                             now: date, makeContainer: box.corruptStoreMaker(), protectedDataAvailable: { true }).get()
        // Corrupt the fresh store too, and recover again at the identical timestamp.
        try Data("corrupt again".utf8).write(to: box.storeURL)
        let second = try PersistentStore.open(schema: box.schema, configuration: box.configuration, backupRoot: box.backupRoot,
                                              now: date, makeContainer: box.corruptStoreMaker(), protectedDataAvailable: { true }).get()
        guard case .movedAside(let a)? = first.notice?.kind, case .movedAside(let b)? = second.notice?.kind else {
            Issue.record("expected two movedAside notices"); return
        }
        #expect(a != b)
        #expect(try Data(contentsOf: b.appendingPathComponent("default.store")) == Data("corrupt again".utf8))
    }

    /// Red if: a move failure deletes or strands files, or the app has no container.
    @Test func ifTheStoreCannotBeMovedTheOriginalsStayPutAndATemporaryStoreOpens() throws {
        let box = try Sandbox()
        let old = try box.plantOldStore()
        let failOnWal: PersistentStore.MoveItem = { from, to in
            if from.lastPathComponent == "default.store-wal" { throw Boom() }
            try FileManager.default.moveItem(at: from, to: to)
        }
        let opened = try PersistentStore.open(schema: box.schema, configuration: box.configuration,
                                              backupRoot: box.backupRoot, makeContainer: box.corruptStoreMaker(),
                                              protectedDataAvailable: { true }, moveItem: failOnWal).get()
        #expect(opened.notice?.kind == .temporary)
        for (relative, bytes) in old where !relative.contains("/") {
            #expect(try Data(contentsOf: box.root.appendingPathComponent(relative)) == bytes, "\(relative) must be restored in place")
        }
        let support = box.root.appendingPathComponent(".default.store_SUPPORT/blob")
        #expect(try Data(contentsOf: support) == Data("support-bytes".utf8))
    }

    @Test func totalFailureIsAResultNotACrash() throws {
        let box = try Sandbox()
        let result = PersistentStore.open(schema: box.schema, configuration: box.configuration,
                                          backupRoot: box.backupRoot, makeContainer: { _, _ in throw Boom() })
        guard case .failure = result else { Issue.record("expected failure"); return }
    }

    @Test func noticeSurvivesUntilDismissed() throws {
        let suite = "notice-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StoreRecoveryNoticeStore(defaults: defaults)
        #expect(store.pending() == nil)
        store.save("hello")
        #expect(StoreRecoveryNoticeStore(defaults: defaults).pending() == "hello")
        store.clear()
        #expect(store.pending() == nil)
    }
}

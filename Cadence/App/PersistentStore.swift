import Foundation
import SwiftData
import UIKit
import SQLite3

/// Opens the SwiftData store, and recovers WITHOUT destroying the user's data when it will not open.
///
/// Recovery order (never deletes anything):
///   1. open normally;
///   1b. if the failure is only TRANSIENT (protected data unavailable while the device is locked, a
///      background launch, a busy/locked/unreadable file, no disk space) the files are NOT touched:
///      a temporary in-memory library opens and the caller retries once the store is readable;
///   2. on a REAL failure (corruption, schema or migration error), MOVE the store files (`default.store`, `-wal`, `-shm`, `.default_SUPPORT`) into a
///      timestamped folder under `backupRoot`, then open a fresh store at the original location;
///   3. if the files cannot be moved (or the fresh store will not open), fall back to an in-memory
///      store and leave every original file where it was;
///   4. only if even that fails does `open` return `.failure`, which the app shows as an error screen.
/// Any recovery returns a `Notice` the UI must show to the user.
enum PersistentStore {
    typealias MakeContainer = @Sendable (Schema, ModelConfiguration) throws -> ModelContainer
    typealias MoveItem = @Sendable (URL, URL) throws -> Void

    struct Opened {
        let container: ModelContainer
        /// Non-nil when the normal store could not be opened and recovery ran.
        let notice: Notice?
    }

    struct Notice: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// The old store was moved to `backup`; a fresh store is in use.
            case movedAside(backup: URL)
            /// The old store could not be moved or a fresh one would not open: a temporary,
            /// in-memory library is in use and the old files were left untouched.
            case temporary
            /// The store is only unreadable for now (e.g. device locked). Nothing was moved. An empty,
            /// in-memory library stands in until the caller retries successfully.
            case deferred
        }
        let kind: Kind

        /// True when the user's library was replaced and the explanation must outlive this launch.
        var isRecovery: Bool { kind != .deferred }

        var message: String {
            switch kind {
            case .movedAside(let backup):
                let place = "\(backup.deletingLastPathComponent().lastPathComponent)/\(backup.lastPathComponent)"
                return "Cadence couldn't open your library, so it started a new, empty one. Your previous library was not deleted. It was moved to \"\(place)\" inside Cadence's app storage, where it can be recovered."
            case .deferred:
                return "Your library can't be read yet, usually because the device is locked or storage is briefly busy. Nothing has been changed or moved, and adding books is off until it can be read. It will appear automatically once it can be read."
            case .temporary:
                return "Cadence couldn't open your library, and couldn't set it aside safely. It is using a temporary library that will not be saved when you quit. Your existing data has not been changed. Restart Cadence, and contact support if this keeps happening."
            }
        }
    }

    struct OpenFailure: Error, Equatable {
        let reason: String
    }

    static var defaultBackupRoot: URL {
        URL.appSupportDirectory.appendingPathComponent("Store Backups", isDirectory: true)
    }

    static let defaultMakeContainer: MakeContainer = { schema, configuration in
        try ModelContainer(for: schema, configurations: configuration)
    }

    /// Whether a failed open is worth moving the store for.
    enum FailureKind: Equatable, Sendable {
        /// The store itself is bad: corruption, or a schema/migration error. Moving it aside is right.
        case real
        /// The store may be fine but cannot be read right now. Never move it.
        case transient
    }

    /// What looking at the store file itself (not SwiftData) says.
    enum FileState: Equatable, Sendable {
        case missing        // nothing to move
        case corrupt        // SQLite says "not a database" / malformed
        case sound          // a healthy SQLite file that SwiftData still would not open
        case unreadable     // locked, busy, permission or I/O trouble: tells us nothing
    }

    /// After this many launches in a row where a SOUND file fails to open, the cause is taken to be a
    /// schema/migration error (deterministic) rather than something passing.
    static let soundFailureThreshold = 3

    /// NSCocoaErrorDomain codes that mean the store is incompatible or unmigratable.
    private static let realCocoaCodes: Set<Int> = [
        134000, 134010, 134020,                    // invalid type, type mismatch, incompatible schema
        134100, 134110, 134111,                    // incompatible version hash, migration error/constraint
        134130, 134140, 134150, 134160, 134170,    // migration: missing source/mapping model, store errors, policy
        259,                                       // NSFileReadCorruptFileError
    ]
    /// SQLite result codes for a damaged database (SQLITE_CORRUPT, SQLITE_NOTADB).
    private static let corruptSQLiteCodes: Set<Int> = [11, 26]
    /// SQLite result codes that mean "not right now": BUSY, LOCKED, READONLY, IOERR, FULL, CANTOPEN, AUTH.
    private static let transientSQLiteCodes: Set<Int> = [5, 6, 8, 10, 13, 14, 23]
    /// NSCocoaErrorDomain: no permission to read/write (file protection), out of space.
    private static let transientCocoaCodes: Set<Int> = [NSFileReadNoPermissionError, NSFileWriteNoPermissionError, NSFileWriteOutOfSpaceError]

    /// Decides if a failed open is a real store problem. Pure.
    ///
    /// SwiftData's own error is generic (`loadIssueModelContainer`) and hides the cause, so the order is:
    /// device locked -> transient; a recognised code in the error chain decides; otherwise the store
    /// FILE decides: corrupt -> real, missing/unreadable -> transient, sound -> transient until it has
    /// failed `soundFailureThreshold` launches in a row (then it is a schema/migration problem).
    static func classify(_ error: Error, protectedDataAvailable: Bool,
                         fileState: FileState, soundFailures: Int) -> FailureKind {
        guard protectedDataAvailable else { return .transient }
        switch codeVerdict(error as NSError, depth: 0) {
        case .real?: return .real
        case .transient?: return .transient
        case nil: break
        }
        switch fileState {
        case .corrupt: return .real
        case .missing, .unreadable: return .transient
        case .sound: return soundFailures >= soundFailureThreshold ? .real : .transient
        }
    }

    private static func codeVerdict(_ error: NSError, depth: Int) -> FailureKind? {
        guard depth < 6 else { return nil }
        if error.domain == NSCocoaErrorDomain {
            if realCocoaCodes.contains(error.code) { return .real }
            if transientCocoaCodes.contains(error.code) { return .transient }
        }
        if error.domain == "NSSQLiteErrorDomain" {
            if corruptSQLiteCodes.contains(error.code) { return .real }
            if transientSQLiteCodes.contains(error.code) { return .transient }
        }
        if let code = error.userInfo["NSSQLiteErrorDomain"] as? Int {
            if corruptSQLiteCodes.contains(code) { return .real }
            if transientSQLiteCodes.contains(code) { return .transient }
        }
        var children: [NSError] = []
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError { children.append(underlying) }
        children += error.userInfo["NSDetailedErrors"] as? [NSError] ?? []
        let verdicts = children.compactMap { codeVerdict($0, depth: depth + 1) }
        if verdicts.contains(.transient) { return .transient }   // a lock beats everything: wait
        return verdicts.first
    }

    /// Looks at the store with SQLite directly. It inspects a private COPY of the store and its -wal in a
    /// temporary folder, so the real files (and their -shm) are never opened, locked or modified.
    static func probeStoreFile(at url: URL) -> FileState {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return .missing }
        let scratch = fm.temporaryDirectory.appendingPathComponent("store-probe-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: scratch.appendingPathComponent(url.lastPathComponent))
            let wal = URL(fileURLWithPath: url.path + "-wal")
            if fm.fileExists(atPath: wal.path) {
                try fm.copyItem(at: wal, to: scratch.appendingPathComponent(wal.lastPathComponent))
            }
        } catch {
            try? fm.removeItem(at: scratch)
            return .unreadable   // cannot even read the bytes: says nothing about the store itself
        }
        defer { try? fm.removeItem(at: scratch) }
        return probeCopy(at: scratch.appendingPathComponent(url.lastPathComponent))
    }

    private static func probeCopy(at url: URL) -> FileState {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        func state(for rc: Int32) -> FileState {
            corruptSQLiteCodes.contains(Int(rc & 0xff)) ? .corrupt : .unreadable
        }
        let opened = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil)
        guard opened == SQLITE_OK else { return state(for: opened) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let prepared = sqlite3_prepare_v2(db, "PRAGMA quick_check(1)", -1, &statement, nil)
        guard prepared == SQLITE_OK else { return state(for: prepared) }
        let stepped = sqlite3_step(statement)
        guard stepped == SQLITE_ROW else { return state(for: stepped) }
        guard let text = sqlite3_column_text(statement, 0) else { return .corrupt }
        return String(cString: text) == "ok" ? .sound : .corrupt
    }

    /// `UIApplication.isProtectedDataAvailable`; true when it cannot be asked (off the main thread).
    static let defaultProtectedDataAvailable: @Sendable () -> Bool = {
        guard Thread.isMainThread else { return true }
        return MainActor.assumeIsolated { UIApplication.shared.isProtectedDataAvailable }
    }

    private static let soundFailureKey = "storeSoundFileOpenFailures"

    static func open(
        schema: Schema,
        configuration: ModelConfiguration,
        backupRoot: URL = defaultBackupRoot,
        now: Date = .now,
        fileManager: FileManager = .default,
        makeContainer: MakeContainer = defaultMakeContainer,
        protectedDataAvailable: @Sendable () -> Bool = defaultProtectedDataAvailable,
        probe: (URL) -> FileState = probeStoreFile,
        defaults: UserDefaults = .standard,
        moveItem: MoveItem = { try FileManager.default.moveItem(at: $0, to: $1) }
    ) -> Result<Opened, OpenFailure> {
        let firstError: Error
        do {
            let container = try makeContainer(schema, configuration)
            defaults.removeObject(forKey: soundFailureKey)
            return .success(Opened(container: container, notice: nil))
        } catch {
            firstError = error
            Log.library.error("ModelContainer failed to open: \(String(describing: error), privacy: .public)")
        }

        // A store that is only unreadable for now is never touched: open in memory and let the caller retry.
        let available = protectedDataAvailable()
        let fileState = available ? probe(configuration.url) : .unreadable
        var soundFailures = defaults.integer(forKey: soundFailureKey)
        if available, fileState == .sound {
            soundFailures += 1
            defaults.set(soundFailures, forKey: soundFailureKey)
        }
        let kind = classify(firstError, protectedDataAvailable: available, fileState: fileState, soundFailures: soundFailures)
        if kind == .transient {
            Log.library.notice("Store unreadable for now; leaving its files untouched and opening in memory")
            do {
                let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
                return .success(Opened(container: try makeContainer(schema, memory), notice: Notice(kind: .deferred)))
            } catch {
                return .failure(OpenFailure(reason: "\(firstError)"))
            }
        }

        // Real failure: move the old store aside. Nothing is deleted.
        defaults.removeObject(forKey: soundFailureKey)
        let backup = uniqueBackupFolder(root: backupRoot, now: now, fileManager: fileManager)
        switch moveStoreFiles(of: configuration.url, into: backup, fileManager: fileManager, moveItem: moveItem) {
        case .success:
            do {
                let fresh = try makeContainer(schema, configuration)
                Log.library.notice("Store recovered: old files moved to \(backup.path, privacy: .public)")
                return .success(Opened(container: fresh, notice: Notice(kind: .movedAside(backup: backup))))
            } catch {
                Log.library.error("Fresh store failed to open too: \(String(describing: error), privacy: .public)")
            }
        case .failure(let error):
            Log.library.error("Could not move the old store aside: \(String(describing: error), privacy: .public)")
        }

        // Last resort: a temporary in-memory store. Original files stay as they are.
        do {
            let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            return .success(Opened(container: try makeContainer(schema, memory), notice: Notice(kind: .temporary)))
        } catch {
            return .failure(OpenFailure(reason: "\(firstError)"))
        }
    }

    // MARK: Moving files

    /// Files that make up one SwiftData store next to `url`: the store, its -wal and -shm, and the
    /// support folder that holds externally stored blobs. SwiftData names that folder from the store
    /// file's name WITHOUT its extension, with a leading dot and a `_SUPPORT` suffix
    /// (`default.store` -> `.default_SUPPORT`, `my.library.sqlite` -> `.my.library_SUPPORT`,
    /// `Noext` -> `.Noext_SUPPORT`; checked against a real SwiftData container on disk).
    /// Files that do not exist are skipped by the mover, so listing one that is absent is harmless.
    static func storeFiles(for url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let supportName = ".\(url.deletingPathExtension().lastPathComponent)_SUPPORT"
        return [url,
                dir.appendingPathComponent(name + "-wal"),
                dir.appendingPathComponent(name + "-shm"),
                dir.appendingPathComponent(supportName, isDirectory: true)]
    }

    private static func uniqueBackupFolder(root: URL, now: Date, fileManager: FileManager) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let stamp = formatter.string(from: now)
        var candidate = root.appendingPathComponent(stamp, isDirectory: true)
        var n = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(stamp)-\(n)", isDirectory: true)
            n += 1
        }
        return candidate
    }

    /// Moves every existing store file into `folder`. If any move fails, files already moved are put
    /// back, so a failed recovery leaves the old store exactly where it was.
    private static func moveStoreFiles(of url: URL, into folder: URL, fileManager: FileManager,
                                       moveItem: MoveItem) -> Result<Void, Error> {
        var moved: [(from: URL, to: URL)] = []
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            for file in storeFiles(for: url) where fileManager.fileExists(atPath: file.path) {
                let destination = folder.appendingPathComponent(file.lastPathComponent)
                try moveItem(file, destination)
                moved.append((file, destination))
            }
            return .success(())
        } catch {
            for item in moved.reversed() {
                do { try moveItem(item.to, item.from) } catch {
                    Log.library.error("Could not restore \(item.from.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
            return .failure(error)
        }
    }
}

/// Remembers a recovery notice across launches until the user dismisses it, so a relaunch before
/// they read it does not lose the explanation of where their old library went.
struct StoreRecoveryNoticeStore {
    static let key = "storeRecoveryNotice"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func pending() -> String? { defaults.string(forKey: Self.key) }
    func save(_ message: String) { defaults.set(message, forKey: Self.key) }
    func clear() { defaults.removeObject(forKey: Self.key) }
}

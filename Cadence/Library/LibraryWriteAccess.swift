import Foundation
import Observation

/// Whether the library may be written to right now.
///
/// While the real store cannot be opened yet (a locked device), Cadence runs on an in-memory
/// stand-in. Anything written to the stand-in is thrown away when the real store reopens, so the
/// stand-in is READ-ONLY: no import, no progress save, no removal. This object is the one home
/// for that state and for the words the user sees about it; the app flips it when the stand-in
/// is installed and when the real store takes over.
@MainActor
@Observable
final class LibraryWriteAccess {
    /// Shown when the user tries to add a book while the library is locked.
    static let readOnlyImportMessage = "Your library is still locked. Unlock your iPhone to add books."
    /// Shown in the reader while nothing can be saved.
    static let readOnlyReaderNotice = "Your library is still locked, so your place isn\u{2019}t being saved. Unlock your iPhone and Cadence will save again."
    nonisolated static let readOnlyTitle = "Library Locked"

    private(set) var isReadOnly: Bool

    init(isReadOnly: Bool = false) { self.isReadOnly = isReadOnly }

    func setReadOnly(_ readOnly: Bool) { isReadOnly = readOnly }
}

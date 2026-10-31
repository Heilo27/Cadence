import Foundation
import OSLog

/// Centralized logging for Cadence. Wraps `os.Logger` so messages show up in the
/// Console app and Xcode's debug console with subsystem/category filtering, and
/// adds a lightweight signpost for timing.
///
/// Filter in Console.app or `log stream` with:  subsystem == "com.heiloprojects.cadence"
enum Log {
    private static let subsystem = "com.heiloprojects.cadence"

    static let speech = Logger(subsystem: subsystem, category: "Speech")
    static let epub = Logger(subsystem: subsystem, category: "EPUB")
    static let reader = Logger(subsystem: subsystem, category: "Reader")
    static let library = Logger(subsystem: subsystem, category: "Library")
    static let prosody = Logger(subsystem: subsystem, category: "Prosody")
    /// Intervals and rate events for the narration pass; view in Instruments (os_signpost).
    static let prosodySignposter = OSSignposter(subsystem: subsystem, category: "Prosody")
}

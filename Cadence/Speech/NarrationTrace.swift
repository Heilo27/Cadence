import Foundation
import OSLog

/// A small on-device event log for narration lifecycle (utterance finishes, queue refills,
/// keep-alive state, app foreground/background), kept as a file in Application Support so it
/// can be pulled off a phone after a locked-screen run:
/// `xcrun devicectl device copy from --device <UDID> --domain-type appDataContainer
///  --domain-identifier <bundle id> --source "Library/Application Support/narration-trace.log" ...`.
/// It records event names and counters only, never book text. Capped: past `maxBytes` the older
/// half is dropped.
@MainActor
final class NarrationTrace {
    static let shared = NarrationTrace()

    private let maxBytes = 64 * 1024
    private let url: URL?
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {
        let dir = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        url = dir?.appendingPathComponent("narration-trace.log")
    }

    /// An error as the trace may hold it: type, domain and code, never its text (which can carry
    /// book text or file names). The one place that decides what an error looks like in the log.
    nonisolated static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(type(of: error)) \(ns.domain)#\(ns.code)"
    }

    func record(_ event: String) {
        Log.speech.notice("trace: \(event, privacy: .public)")
        guard let url, let data = "\(formatter.string(from: Date())) \(event)\n".data(using: .utf8) else { return }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
           size > maxBytes {
            trimToNewerHalf(url)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)      // first write: the file does not exist yet
        }
    }

    private func trimToNewerHalf(_ url: URL) {
        guard let old = try? Data(contentsOf: url) else { return }
        let kept = old.suffix(maxBytes / 2)
        // Start at a line boundary.
        let start = kept.firstIndex(of: UInt8(ascii: "\n")).map { kept.index(after: $0) } ?? kept.startIndex
        try? Data(kept[start...]).write(to: url)
    }
}

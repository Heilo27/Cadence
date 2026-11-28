import Foundation
import SwiftData

/// DEBUG-ONLY: seeds the library with the EPUBs bundled under
/// `Resources/SampleBooks/` so the app has real books to test in the simulator
/// (which has no Files/Mail to share from). Runs once; wrapped in `#if DEBUG`
/// so nothing here — code or sample files — ships in a release build.
enum SampleBookSeeder {
    private static let seededKey = "sampleBooksSeeded_v2"

    @MainActor
    static func seedIfNeeded(importer: BookImporter, context: ModelContext) async {
        #if DEBUG
        // The test host must not import books: they feed the background prosody pass.
        guard !AppEnvironment.isUnitTestHost(environment: ProcessInfo.processInfo.environment) else { return }
        // A read-only stand-in library cannot take books; try again once the real one is open.
        guard !importer.access.isReadOnly else { return }
        guard !UserDefaults.standard.bool(forKey: seededKey) else { return }

        // Only seed an empty library — never clobber real books the tester added.
        let existing = (try? context.fetch(FetchDescriptor<Book>()))?.count ?? 0
        guard existing == 0 else {
            UserDefaults.standard.set(true, forKey: seededKey)
            return
        }

        guard let dir = Bundle.main.url(forResource: "SampleBooks", withExtension: nil),
              let urls = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)
        else { return }

        let epubs = urls.filter { $0.pathExtension.lowercased() == "epub" }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
        guard !epubs.isEmpty else { return }

        await importer.importURLs(epubs, context: context)
        UserDefaults.standard.set(true, forKey: seededKey)
        #endif
    }
}

import SwiftUI

/// Shown instead of the library when no store could be opened at all, not even a fresh one.
/// Better than a crash loop: the user can read what happened and the files are untouched.
struct StoreFailureView: View {
    let reason: String

    var body: some View {
        ContentUnavailableView {
            Label("Cadence Can\u{2019}t Open Your Library", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Your books and reading positions have not been deleted. Restart Cadence, and if this keeps happening, free up some storage space and try again.\n\n\(reason)")
        }
    }
}

import SwiftUI

/// Table of contents. Tapping a chapter jumps the reader (and the voice) there.
struct ChapterListSheet: View {
    let session: ReadingSession
    let onPick: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let document = session.documentChapters {
                    ForEach(Array(document.enumerated()), id: \.offset) { index, chapter in
                        Button { onPick(index) } label: {
                            HStack {
                                Text(chapter.title).lineLimit(1)
                                    .foregroundStyle(index == session.chapterIndex
                                                     ? CadenceTheme.accent : .primary)
                                Spacer()
                                if index == session.chapterIndex {
                                    Image(systemName: "book.fill")
                                        .foregroundStyle(CadenceTheme.accent).font(.caption)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

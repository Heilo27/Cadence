import SwiftUI

/// Manage pronunciation corrections — teach the reader how to say names and
/// unusual words. Each entry maps a written word to a phonetic respelling that
/// the voice speaks instead, without changing the on-screen text.
struct PronunciationView: View {
    @Bindable var lexicon: PronunciationLexicon
    @State private var newWord = ""
    @State private var newSpokenAs = ""

    var body: some View {
        Form {
            Section {
                TextField("Word (e.g. Hermione)", text: $newWord)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                TextField("Say it like (e.g. her my oh nee)", text: $newSpokenAs)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button {
                    lexicon.add(word: newWord, spokenAs: newSpokenAs)
                    newWord = ""; newSpokenAs = ""
                } label: {
                    Label("Add Correction", systemImage: "plus.circle.fill")
                }
                .disabled(newWord.trimmingCharacters(in: .whitespaces).isEmpty
                          || newSpokenAs.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Add a Correction")
            } footer: {
                Text("Type the word as it appears, then spell it the way it should sound. Corrections apply to every book.")
            }

            if !lexicon.entries.isEmpty {
                Section("Corrections") {
                    ForEach(lexicon.entries) { entry in
                        HStack {
                            Text(entry.word).fontWeight(.medium)
                            Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                            Text(entry.spokenAs).foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { indexSet in
                        for i in indexSet { lexicon.remove(lexicon.entries[i]) }
                    }
                }
            }
        }
        .navigationTitle("Pronunciation")
        .navigationBarTitleDisplayMode(.inline)
    }
}

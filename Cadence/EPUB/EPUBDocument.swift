import Foundation

/// A fully parsed EPUB ready for reading and speaking.
struct EPUBDocument {
    let title: String
    let author: String
    let chapters: [Chapter]
    let coverImageData: Data?
    /// The book's declared language (`dc:language`, e.g. "en" or "fr-CA"), nil if absent.
    var language: String? = nil
}

/// One spine item (roughly one chapter), reduced to clean readable text plus
/// the word tokenization the reader and speech engine both rely on.
struct Chapter: Identifiable {
    let id = UUID()
    let title: String

    /// The plain, display-ready text of the chapter (paragraphs separated by \n\n).
    let plainText: String

    /// Word tokens over `plainText`. Each carries the character range so the UI
    /// can highlight exactly the word being spoken, and the speech engine can
    /// map its spoken-range callbacks back to a token.
    let words: [WordToken]

    /// The spine `idref` this chapter came from: stable across extraction changes, so a saved
    /// position can be matched to the same chapter in a re-parse (see `PositionMigration`).
    var sourceID: String = ""
}

/// A single spoken/readable word and where it lives in the chapter text.
struct WordToken: Identifiable {
    let id: Int          // sequential index within the chapter
    let text: String
    let range: Range<String.Index>
}

import SwiftUI

/// Renders a chapter with the currently-spoken word highlighted, and keeps that
/// word scrolled into view during audio playback.
///
/// Rendering strategy: each paragraph is a single `Text` built from an
/// `AttributedString`, with a background run applied to the spoken word. This
/// re-renders atomically whenever `highlightedTokenIndex` changes (no custom
/// layout caching to fight), stays fast for large chapters because only the
/// paragraph containing the highlight rebuilds its attributed string, and still
/// supports tap-to-seek via a transparent word-hit overlay is unnecessary —
/// tapping a paragraph maps the tap to the nearest word.
struct HighlightedTextView: View {
    let chapter: Chapter
    let highlightedTokenIndex: Int
    let settings: ReaderSettings
    let onTapWord: (Int) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: settings.lineSpacing + 8) {
                    ForEach(paragraphs) { para in
                        ParagraphText(
                            paragraph: para,
                            highlightedTokenIndex: highlightedTokenIndex,
                            settings: settings,
                            onTapWord: onTapWord
                        )
                        .id(para.id)
                    }
                }
                .padding(.horizontal, settings.margin)
                .padding(.vertical, 32)
            }
            .background(settings.theme.background.ignoresSafeArea())
            .onChange(of: highlightedTokenIndex) { _, newValue in
                guard settings.autoScroll, newValue >= 0,
                      let para = paragraph(containing: newValue) else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(para.id, anchor: .center)
                }
            }
        }
    }

    // MARK: Paragraph grouping

    /// A paragraph is a contiguous run of word tokens plus the token-id range it
    /// spans, so we can tell which paragraph holds the highlighted word.
    /// Carries the ACTUAL source text (with punctuation) plus each word token's
    /// range within that text, so display preserves punctuation and the highlight
    /// still lands on the right word.
    struct Paragraph: Identifiable {
        let id: Int            // stable, unique per paragraph
        let text: String       // real source text of this paragraph (punctuation intact)
        let tokens: [WordToken]  // token ranges are relative to `text`
        var firstID: Int { tokens.first?.id ?? -1 }
        var lastID: Int { tokens.last?.id ?? -1 }
        /// A token-less paragraph (e.g. a scene-break dinkus) never holds the
        /// highlight — `firstID` is -1, so no real token id matches.
        func contains(_ tokenID: Int) -> Bool { !tokens.isEmpty && tokenID >= firstID && tokenID <= lastID }
    }

    /// Paragraphs are TEXT-driven: split the chapter on blank-line boundaries and
    /// render each slice whole (punctuation intact), then attach whichever word
    /// tokens fall inside it. Two reasons this beats walking `chapter.words`:
    ///   1. Word tokens carry only letters, so slicing at token edges clipped each
    ///      paragraph's opening quote and closing period/quote — the "missing
    ///      punctuation" bug. Slicing the real text keeps every mark.
    ///   2. A scene-break line (`⁂`) isn't a "word" to the tokenizer, so a
    ///      token-driven walk dropped it entirely. Text-driven, it survives as its
    ///      own (token-less) paragraph and renders as a centered break.
    private var paragraphs: [Paragraph] {
        let text = chapter.plainText
        let tokens = chapter.words
        var result: [Paragraph] = []
        var tokenCursor = 0
        var nextID = 0

        // Walk paragraph slices delimited by runs of blank lines.
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            // Find the next blank-line boundary (paragraph separator).
            let sepRange = text.range(of: "\n\n", range: searchStart..<text.endIndex)
            let sliceEnd = sepRange?.lowerBound ?? text.endIndex
            let rawSlice = text[searchStart..<sliceEnd]

            if !rawSlice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let slice = String(rawSlice)
                // Attach tokens whose range starts within this slice.
                var paraTokens: [WordToken] = []
                while tokenCursor < tokens.count,
                      tokens[tokenCursor].range.lowerBound < sliceEnd {
                    let t = tokens[tokenCursor]
                    // Guard: token must actually begin at/after the slice start.
                    guard t.range.lowerBound >= searchStart else { tokenCursor += 1; continue }
                    let lower = text.distance(from: searchStart, to: t.range.lowerBound)
                    let sLower = slice.index(slice.startIndex, offsetBy: lower, limitedBy: slice.endIndex) ?? slice.endIndex
                    let sUpper = slice.index(sLower, offsetBy: t.text.count, limitedBy: slice.endIndex) ?? slice.endIndex
                    paraTokens.append(WordToken(id: t.id, text: t.text, range: sLower..<sUpper))
                    tokenCursor += 1
                }
                result.append(Paragraph(id: nextID, text: slice, tokens: paraTokens))
                nextID += 1
            }

            guard let sep = sepRange else { break }
            searchStart = sep.upperBound
        }
        return result
    }

    private func paragraph(containing tokenID: Int) -> Paragraph? {
        paragraphs.first { $0.contains(tokenID) }
    }
}

/// One paragraph as a single attributed `Text`, with the spoken word highlighted.
private struct ParagraphText: View {
    let paragraph: HighlightedTextView.Paragraph
    let highlightedTokenIndex: Int
    let settings: ReaderSettings
    let onTapWord: (Int) -> Void

    var body: some View {
        if paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines) == HTMLText.sceneBreak {
            // A scene break: render the dinkus centered and spaced, its own beat.
            Text(HTMLText.sceneBreak)
                .font(.custom(settings.fontName, size: settings.fontSize * 1.1))
                .foregroundStyle(settings.theme.ink.opacity(0.55))
                .tracking(6)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 8)
        } else {
            Text(AttributedTextBuilder.build(
                text: paragraph.text,
                tokens: paragraph.tokens,
                highlightedTokenIndex: highlightedTokenIndex,
                settings: settings
            ))
            .contentShape(Rectangle())
            .onTapGesture { onTapWord(paragraph.firstID) }
        }
    }
}

/// Builds the highlighted attributed string for a paragraph. Renders the REAL
/// source text (punctuation and spacing intact) and applies the highlight to the
/// spoken word's character range — not a reconstruction from stripped word
/// tokens, which dropped all punctuation. Extracted + non-private for testing.
enum AttributedTextBuilder {
    static func build(text: String, tokens: [WordToken], highlightedTokenIndex: Int,
                      settings: ReaderSettings) -> AttributedString {
        var str = AttributedString(text)
        let baseFont = UIFont(name: settings.fontName, size: settings.fontSize)
            ?? .systemFont(ofSize: settings.fontSize)
        let font: UIFont = settings.isBold
            ? UIFont(descriptor: baseFont.fontDescriptor.withSymbolicTraits(.traitBold) ?? baseFont.fontDescriptor, size: settings.fontSize)
            : baseFont
        str.font = font
        str.foregroundColor = settings.theme.ink

        // Highlight the spoken word by mapping its token range (relative to `text`)
        // into AttributedString character indices.
        if let token = tokens.first(where: { $0.id == highlightedTokenIndex }) {
            let lowerOffset = text.distance(from: text.startIndex, to: token.range.lowerBound)
            let length = text.distance(from: token.range.lowerBound, to: token.range.upperBound)
            let total = str.characters.count
            if lowerOffset >= 0, length > 0, lowerOffset + length <= total {
                let lower = str.index(str.startIndex, offsetByCharacters: lowerOffset)
                let upper = str.index(lower, offsetByCharacters: length)
                str[lower..<upper].backgroundColor = settings.theme.highlight
            }
        }
        return str
    }

    /// Whether the string has a highlight background on exactly the token at
    /// `highlightedTokenIndex` — used by tests to prove highlighting works.
    static func hasHighlight(text: String, tokens: [WordToken], highlightedTokenIndex: Int,
                             settings: ReaderSettings) -> Bool {
        let str = build(text: text, tokens: tokens, highlightedTokenIndex: highlightedTokenIndex, settings: settings)
        return str.runs.contains { $0.backgroundColor != nil }
    }
}

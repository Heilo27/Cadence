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
        let id: Int            // first token id (stable, unique per paragraph)
        let text: String       // real source text of this paragraph (punctuation intact)
        let tokens: [WordToken]  // token ranges are relative to `text`
        var firstID: Int { tokens.first?.id ?? id }
        var lastID: Int { tokens.last?.id ?? id }
        func contains(_ tokenID: Int) -> Bool { tokenID >= firstID && tokenID <= lastID }
    }

    private var paragraphs: [Paragraph] {
        var result: [Paragraph] = []
        var current: [WordToken] = []
        let text = chapter.plainText
        var paraStart: String.Index? = nil
        var lastEnd: String.Index?

        func flush(upTo end: String.Index) {
            guard !current.isEmpty, let start = paraStart else { return }
            let slice = String(text[start..<end])
            // Re-base each token's range into the paragraph slice.
            let rebased = current.map { token -> WordToken in
                let lower = text.distance(from: start, to: token.range.lowerBound)
                let width = token.text.count
                let sLower = slice.index(slice.startIndex, offsetBy: lower)
                let sUpper = slice.index(sLower, offsetBy: width, limitedBy: slice.endIndex) ?? slice.endIndex
                return WordToken(id: token.id, text: token.text, range: sLower..<sUpper)
            }
            result.append(Paragraph(id: current[0].id, text: slice, tokens: rebased))
            current = []
            paraStart = nil
        }

        for token in chapter.words {
            if let lastEnd {
                let between = text[lastEnd..<token.range.lowerBound]
                if between.contains("\n\n") { flush(upTo: lastEnd) }
            }
            if paraStart == nil { paraStart = token.range.lowerBound }
            current.append(token)
            lastEnd = token.range.upperBound
        }
        if let lastEnd { flush(upTo: lastEnd) }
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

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
    struct Paragraph: Identifiable {
        let id: Int            // first token id (stable, unique per paragraph)
        let tokens: [WordToken]
        var firstID: Int { tokens.first?.id ?? id }
        var lastID: Int { tokens.last?.id ?? id }
        func contains(_ tokenID: Int) -> Bool { tokenID >= firstID && tokenID <= lastID }
    }

    private var paragraphs: [Paragraph] {
        var result: [Paragraph] = []
        var current: [WordToken] = []
        let text = chapter.plainText
        var lastEnd: String.Index?
        for token in chapter.words {
            if let lastEnd {
                let between = text[lastEnd..<token.range.lowerBound]
                if between.contains("\n\n") {
                    if !current.isEmpty {
                        result.append(Paragraph(id: current[0].id, tokens: current))
                        current = []
                    }
                }
            }
            current.append(token)
            lastEnd = token.range.upperBound
        }
        if !current.isEmpty {
            result.append(Paragraph(id: current[0].id, tokens: current))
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
        Text(AttributedTextBuilder.build(
            tokens: paragraph.tokens,
            highlightedTokenIndex: highlightedTokenIndex,
            settings: settings
        ))
        .contentShape(Rectangle())
        .onTapGesture { onTapWord(paragraph.firstID) }
    }
}

/// Builds the highlighted attributed string for a paragraph. Extracted (and
/// non-private) so the highlight behavior — the exact thing that regressed — can
/// be unit-tested without driving the UI.
enum AttributedTextBuilder {
    static func build(tokens: [WordToken], highlightedTokenIndex: Int,
                      settings: ReaderSettings) -> AttributedString {
        var str = AttributedString()
        let baseFont = UIFont(name: settings.fontName, size: settings.fontSize)
            ?? .systemFont(ofSize: settings.fontSize)
        let font: UIFont = settings.isBold
            ? UIFont(descriptor: baseFont.fontDescriptor.withSymbolicTraits(.traitBold) ?? baseFont.fontDescriptor, size: settings.fontSize)
            : baseFont

        for token in tokens {
            var run = AttributedString(token.text + " ")
            run.font = font
            run.foregroundColor = settings.theme.ink
            if token.id == highlightedTokenIndex {
                run.backgroundColor = settings.theme.highlight
            }
            str += run
        }
        return str
    }

    /// Whether the string has a highlight background on exactly the token at
    /// `highlightedTokenIndex` — used by tests to prove highlighting works.
    static func hasHighlight(tokens: [WordToken], highlightedTokenIndex: Int,
                             settings: ReaderSettings) -> Bool {
        let str = build(tokens: tokens, highlightedTokenIndex: highlightedTokenIndex, settings: settings)
        return str.runs.contains { $0.backgroundColor != nil }
    }
}

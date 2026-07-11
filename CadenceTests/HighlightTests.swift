import Testing
import SwiftUI
@testable import Cadence

/// Proves the word-highlight render logic: the highlighted token — and only it —
/// gets a background, moving the index moves the highlight, AND the rendered text
/// preserves punctuation (the bug where display was rebuilt from stripped word
/// tokens and dropped every comma/period/quote).
@MainActor
struct HighlightTests {
    private let sample = "One, two three! \"Four,\" five."
    private func tokens() -> [WordToken] {
        Tokenizer.tokenize(sample)
    }

    @Test func rendersFullPunctuation() {
        let settings = ReaderSettings()
        let str = AttributedTextBuilder.build(
            text: sample, tokens: tokens(), highlightedTokenIndex: -1, settings: settings)
        let rendered = String(str.characters)
        // Every punctuation mark from the source must survive to the display.
        #expect(rendered == sample, "punctuation lost: '\(rendered)' != '\(sample)'")
        #expect(rendered.contains(","))
        #expect(rendered.contains("!"))
        #expect(rendered.contains("\""))
        #expect(rendered.contains("."))
    }

    @Test func highlightsTheTargetToken() {
        let settings = ReaderSettings()
        settings.theme = .sepia
        let t = tokens()
        #expect(!AttributedTextBuilder.hasHighlight(
            text: sample, tokens: t, highlightedTokenIndex: -1, settings: settings))
        #expect(AttributedTextBuilder.hasHighlight(
            text: sample, tokens: t, highlightedTokenIndex: 2, settings: settings))
    }

    @Test func exactlyOneWordHighlighted() {
        let settings = ReaderSettings()
        settings.theme = .light
        let str = AttributedTextBuilder.build(
            text: sample, tokens: tokens(), highlightedTokenIndex: 1, settings: settings)
        // Exactly one contiguous highlighted run, and it's the target word.
        let highlighted = str.runs.filter { $0.backgroundColor != nil }
        #expect(highlighted.count == 1)
        if let run = highlighted.first {
            #expect(String(str[run.range].characters) == "two")
        }
    }

    @Test func highlightMovesWithIndex() {
        let settings = ReaderSettings()
        let t = tokens()
        func highlightedText(_ idx: Int) -> String? {
            let str = AttributedTextBuilder.build(
                text: sample, tokens: t, highlightedTokenIndex: idx, settings: settings)
            guard let run = str.runs.first(where: { $0.backgroundColor != nil }) else { return nil }
            return String(str[run.range].characters)
        }
        #expect(highlightedText(0) == "One")
        #expect(highlightedText(2) == "three")
        #expect(highlightedText(0) != highlightedText(2))
    }
}

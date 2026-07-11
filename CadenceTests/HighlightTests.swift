import Testing
import SwiftUI
@testable import Cadence

/// Proves the word-highlight render logic: the highlighted token — and only it —
/// gets a background, and moving the index moves the highlight. This is the exact
/// behavior that regressed (badge advanced but nothing lit up).
@MainActor
struct HighlightTests {
    private func tokens() -> [WordToken] {
        Tokenizer.tokenize("One two three four five.")
    }

    @Test func highlightsTheTargetToken() {
        let settings = ReaderSettings()
        settings.theme = .sepia
        let t = tokens()
        // No highlight when index is out of range.
        #expect(!AttributedTextBuilder.hasHighlight(tokens: t, highlightedTokenIndex: -1, settings: settings))
        // Highlight present when a real token is targeted.
        #expect(AttributedTextBuilder.hasHighlight(tokens: t, highlightedTokenIndex: 2, settings: settings))
    }

    @Test func exactlyOneRunIsHighlighted() {
        let settings = ReaderSettings()
        settings.theme = .light
        let t = tokens()
        let str = AttributedTextBuilder.build(tokens: t, highlightedTokenIndex: 1, settings: settings)
        let highlighted = str.runs.filter { $0.backgroundColor != nil }
        #expect(highlighted.count == 1, "expected exactly one highlighted run, got \(highlighted.count)")
    }

    @Test func highlightMovesWithIndex() {
        let settings = ReaderSettings()
        let t = tokens()
        // The highlighted run's text should differ as the index advances.
        func highlightedText(_ idx: Int) -> String? {
            let str = AttributedTextBuilder.build(tokens: t, highlightedTokenIndex: idx, settings: settings)
            guard let run = str.runs.first(where: { $0.backgroundColor != nil }) else { return nil }
            return String(str[run.range].characters)
        }
        let a = highlightedText(0)
        let b = highlightedText(3)
        #expect(a != nil && b != nil)
        #expect(a != b, "highlight did not move with the index (\(a ?? "nil") == \(b ?? "nil"))")
    }
}

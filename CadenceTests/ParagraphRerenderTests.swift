import Testing
import SwiftUI
import UIKit
import Observation
@testable import Cadence

/// TASK-032: each spoken word must re-render only the paragraph that holds it. Before, every
/// paragraph the lazy stack had instantiated rebuilt its attributed string on every word.
@MainActor
struct ParagraphRerenderTests {

    // Not private: the @Observable macro expansion refers to the type by name.
    @Observable @MainActor final class Spoken { var index = 0 }

    private struct Host: View {
        let spoken: Spoken
        let chapter: Chapter
        let settings: ReaderSettings
        var body: some View {
            HighlightedTextView(chapter: chapter, highlightedTokenIndex: spoken.index, settings: settings,
                                onTap: {}, onLongPressWord: { _ in }, onReadFromWord: { _ in })
        }
    }

    private static func settle(_ window: UIWindow) async {
        for _ in 0..<4 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    @Test func aSpokenWordRerendersOnlyItsOwnParagraph() async throws {
        #if DEBUG
        let paragraphCount = 40
        let text = (0..<paragraphCount).map { p in
            (0..<12).map { "word\(p)x\($0)" }.joined(separator: " ") + "."
        }.joined(separator: "\n\n")
        let chapter = Chapter(title: "T", plainText: text, words: Tokenizer.tokenize(text))

        let settings = ReaderSettings()
        let savedAutoScroll = settings.autoScroll
        settings.autoScroll = false          // a scroll would change which paragraphs are instantiated
        defer { settings.autoScroll = savedAutoScroll }

        let spoken = Spoken()
        let controller = UIHostingController(rootView: Host(spoken: spoken, chapter: chapter, settings: settings))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        await Self.settle(window)

        // Words 1...6 are all in paragraph 0 (12 words each), so the same paragraph holds each one.
        var perWord: [Int] = []
        for word in 1...6 {
            let before = AttributedTextBuilder.buildCount
            spoken.index = word
            await Self.settle(window)
            perWord.append(AttributedTextBuilder.buildCount - before)
        }
        window.isHidden = true
        let sorted = perWord.sorted()
        let median = sorted[sorted.count / 2]
        print("PARAGRAPH-BUILDS per_word=\(perWord) median=\(median)")
        #expect(median <= 1, "each word rebuilt \(perWord) paragraphs; only the one holding it should")
        #expect(perWord.allSatisfy { $0 >= 1 }, "the highlighted paragraph must still rebuild")
        #endif
    }
}

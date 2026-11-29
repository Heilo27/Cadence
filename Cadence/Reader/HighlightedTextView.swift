import SwiftUI

/// Renders a chapter with the currently-spoken word highlighted, and keeps that
/// word scrolled into view during audio playback.
///
/// Rendering strategy: each paragraph is a single `Text` built from an
/// `AttributedString`, with a background run applied to the spoken word. This
/// re-renders atomically whenever `highlightedTokenIndex` changes (no custom
/// layout caching to fight), stays fast for large chapters because only the
/// paragraph containing the highlight rebuilds its attributed string, and still
/// supports hold-to-seek via a transparent word-hit overlay is unnecessary —
/// holding a paragraph moves playback to the start of that paragraph.
struct HighlightedTextView: View {
    let chapter: Chapter
    let highlightedTokenIndex: Int
    let settings: ReaderSettings
    /// A plain tap on a paragraph: only toggles the bars (RDR-1 AC3). It is handled on the paragraph
    /// itself, beside its touch-and-hold, because a child long press would otherwise swallow the
    /// parent's tap.
    let onTap: () -> Void
    /// A touch-and-hold on a paragraph, with the paragraph's first word (RDR-1 AC3).
    let onLongPressWord: (Int) -> Void
    /// The VoiceOver action on a paragraph (RDR-1 AC5), the same move as the touch-and-hold.
    let onReadFromWord: (Int) -> Void
    /// Called (debounced) with the word at the top of the page after the reader scrolls while
    /// narration is stopped, so the place survives closing the book.
    var onVisibleTopWord: ((Int) -> Void)?
    /// Called on every scroll phase change (finger down, drag, fling, stop), so the reader chrome can
    /// tell a tap from the touches that belong to a scroll.
    var onScrollPhaseChange: ((ScrollPhase, ScrollPhase) -> Void)?
    /// The 0.5 s press of a touch-and-hold succeeded (finger still down): the moment its eligibility is
    /// decided, before the finger lifts (RDR-1 AC3).
    var onHoldRecognised: (() -> Void)?

    @Environment(\.scenePhase) private var scenePhase
    /// Drives the restore scroll on open (`scrollTo`).
    @State private var scrollPosition = ScrollPosition()
    /// Measured paragraph frames and scroll offset; read to save and to restore, never to draw, so a
    /// reference type that does not re-render the view when it changes.
    @State private var place = ScrollPlaceTracker()
    @State private var restoreOutcome = RestoreOutcome.restoring
    /// The word last reported from scrolling, so the resulting highlight change does not scroll back.
    @State private var lastReportedWord: Int?
    /// How long the scroll must rest before its position is reported.
    static let scrollReportDelay: Duration = .milliseconds(250)
    /// Coordinate space of the scroll content: paragraph frames in it do not move while scrolling.
    private static let contentSpace = "readerContent"

    /// Splitting a chapter is O(chapter); the cache does it once per chapter, not per spoken word.
    @State private var paragraphCache = ParagraphCache()
    private var paragraphs: [Paragraph] { paragraphCache.paragraphs(for: chapter) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: settings.lineSpacing + 8) {
                    ForEach(paragraphs) { para in
                        ParagraphText(
                            paragraph: para,
                            // Only the paragraph holding the spoken word gets it. Every other paragraph is
                            // handed the same "none" each word, so SwiftUI sees unchanged input and does not
                            // rebuild its attributed string (TASK-032).
                            highlightedTokenIndex: para.contains(highlightedTokenIndex) ? highlightedTokenIndex : -1,
                            settings: settings,
                            onTap: onTap,
                            onLongPressWord: onLongPressWord,
                            onReadFromWord: onReadFromWord,
                            onHoldRecognised: onHoldRecognised
                        )
                        .id(para.id)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.contentSpace)) } action: { frame in
                            place.setFrame(frame, paragraph: para.id, chapter: chapter.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, settings.margin)
                .padding(.vertical, 32)
                .coordinateSpace(.named(Self.contentSpace))
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: ScrollPlaceTracker.Offset.self) { geometry in
                ScrollPlaceTracker.Offset(y: geometry.contentOffset.y, insetTop: geometry.contentInsets.top)
            } action: { _, offset in
                place.setOffset(offset, chapter: chapter.id)
                if place.userMovedPage { scheduleReport() }
            }
            .onScrollPhaseChange { old, new in
                place.phaseChanged(to: new)
                if new == .idle, place.userMovedPage { scheduleReport() }
                onScrollPhaseChange?(old, new)
            }
            .task { await restorePlace() }
            #if DEBUG
            .overlay(alignment: .topLeading) {
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityIdentifier("reader.restoreState")
                    .accessibilityValue(restoreOutcome.rawValue)
            }
            #endif
            .background(settings.theme.background.ignoresSafeArea())
            .onChange(of: highlightedTokenIndex) { _, newValue in
                guard settings.autoScroll, newValue >= 0, newValue != lastReportedWord,
                      let para = paragraph(containing: newValue) else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(para.id, anchor: .center)
                }
            }
            // Closing the book or backgrounding it must not lose a scroll still waiting out its delay.
            .onChange(of: scenePhase) { _, phase in if phase != .active { reportNow() } }
            .onDisappear { reportNow() }
        }
    }

    // MARK: Place: save on scroll, restore on open

    /// Report after the scroll has rested for `scrollReportDelay`; each new movement restarts the wait.
    private func scheduleReport() {
        place.debounce = Task {
            try? await Task.sleep(for: Self.scrollReportDelay)   // cancelled = a newer scroll took over
            guard !Task.isCancelled else { return }
            reportNow()
        }
    }

    /// Report the word at the top of the page now, if the reader moved the page since the last report.
    private func reportNow() {
        place.debounce?.cancel()
        guard place.userMovedPage, let report = onVisibleTopWord,
              let word = place.topWord(chapter: chapter.id, paragraphs: paragraphs) else { return }
        place.userMovedPage = false
        lastReportedWord = word
        report(word)
    }

    /// Scroll so the saved word sits at the top of the page. `scrollTo` lands on its paragraph; the
    /// word's place inside that paragraph is then closed in by measuring where it actually is, because
    /// lazily laid-out paragraphs above it are estimated until realised.
    private func restorePlace() async {
        note(.restoring)
        let word = highlightedTokenIndex
        guard let para = paragraph(containing: word),
              para.id != paragraphs.first(where: { !$0.tokens.isEmpty })?.id || word != para.firstID
        else { note(.skipped); return }      // the first word is the top of the chapter, where a new scroll view already is
        let fraction = ScrollPlace.fraction(ofWord: word, text: para.text, tokens: para.tokens)
        // First land on the paragraph. A long jump lands on an estimate (the paragraphs above it are not
        // laid out yet), and the paragraph's measured frame is not to be trusted until the page has
        // stopped moving: the lazy stack leaves a stale frame on every paragraph it has laid out and
        // moved on from. So ask again by id until two asks in a row land the page at the same place.
        var landed: CGFloat?
        var steady = 0
        let began = ContinuousClock.now
        place.readerTookOver = false
        for _ in 0..<40 {
            if yieldToReader() { return }
            scrollPosition.scrollTo(id: para.id, anchor: .top)
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            guard let probe = place.probeY(chapter: chapter.id) else { continue }
            if let landed, abs(probe - landed) < 1 { steady += 1 } else { steady = 0 }
            landed = probe
            if steady >= 2, ContinuousClock.now - began >= Self.restoreHold { break }
        }
        // Once settled the stored position is cleared: left in place, SwiftUI re-applies it whenever the
        // scroll view's safe area changes (the status bar hiding with the bars), yanking the page back.
        var aim = RestoreAim()
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            if yieldToReader() { return }
            guard let error = place.offsetError(chapter: chapter.id, paragraph: para.id, fraction: fraction),
                  let probe = place.probeY(chapter: chapter.id) else { continue }
            if abs(error) < 1 { scrollPosition = ScrollPosition(); note(.settled); return }
            scrollPosition.scrollTo(y: aim.next(probe: probe, error: error))
        }
        // Not settled: the page is where it can get to (the end of a chapter cannot scroll far enough
        // to put its last words at the top), so it is left there and the stored ask is dropped.
        scrollPosition = ScrollPosition()
        note(.gaveUp)
        Log.reader.error("restore did not settle on word \(word) in chapter \(chapter.id)")
    }

    private func yieldToReader() -> Bool {
        guard place.readerTookOver else { return false }
        scrollPosition = ScrollPosition()
        note(.yielded)
        return true
    }

    private func note(_ outcome: RestoreOutcome) {
        #if DEBUG
        restoreOutcome = outcome
        #endif
    }

    private static var restoreHold: Duration {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["CADENCE_UITEST_RESTORE_HOLD_MS"], let ms = Int(raw), ms > 0 {
            return .milliseconds(ms)
        }
        #endif
        return .zero
    }

    private enum RestoreOutcome: String {
        case restoring, yielded, settled, gaveUp, skipped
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
    static func paragraphs(for chapter: Chapter) -> [Paragraph] {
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

/// Remembers the paragraph split of the chapter being shown. A reference type held in `@State`,
/// so filling it during `body` does not itself trigger another render.
final class ParagraphCache {
    private var chapterID: UUID?
    private var cached: [HighlightedTextView.Paragraph] = []
    /// How many times a chapter was actually split (for tests).
    private(set) var splitCount = 0

    func paragraphs(for chapter: Chapter) -> [HighlightedTextView.Paragraph] {
        if chapterID == chapter.id { return cached }
        cached = HighlightedTextView.paragraphs(for: chapter)
        chapterID = chapter.id
        splitCount += 1
        return cached
    }
}

/// One paragraph as a single attributed `Text`, with the spoken word highlighted.
private struct ParagraphText: View {
    let paragraph: HighlightedTextView.Paragraph
    let highlightedTokenIndex: Int
    let settings: ReaderSettings
    let onTap: () -> Void
    let onLongPressWord: (Int) -> Void
    let onReadFromWord: (Int) -> Void
    let onHoldRecognised: (() -> Void)?

    /// How long the finger must stay down. Longer than the system's default press so a slow tap or
    /// the start of a scroll never counts; the press is cancelled if the finger moves, so it never
    /// fights the scroll view's drag.
    static let holdDuration = 0.5
    /// How far the finger may travel after the hold completes and still count as holding (the same slop
    /// the press itself allows before the hold completes).
    static let holdSlop: CGFloat = 10

    /// The paragraph's own size, to tell a hold on the text from one that landed beside it.
    @State private var size: CGSize = .zero

    /// A touch-and-hold (RDR-1 AC3): the finger stays down for `holdDuration`, and the move happens when
    /// it lifts, so a hold that turns into a drag can still be a scroll and move nothing.
    private var hold: some Gesture {
        LongPressGesture(minimumDuration: Self.holdDuration, maximumDistance: Self.holdSlop)
            .onEnded { _ in onHoldRecognised?() }
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onEnded { value in
                guard case .second(true, let drag?) = value,
                      Self.holdCounts(startedAt: drag.startLocation, travelled: drag.translation, in: size)
                else { return }
                onLongPressWord(paragraph.firstID)
            }
    }

    /// Whether a finished hold moves the place: it began inside the paragraph's text column (the whole column
    /// width, ragged-right gaps included), not in the margin outside it (the touch is delivered to the paragraph
    /// from anywhere across the page width), and the
    /// finger did not drag after the hold completed.
    static func holdCounts(startedAt start: CGPoint, travelled: CGSize, in size: CGSize) -> Bool {
        CGRect(origin: .zero, size: size).contains(start) && hypot(travelled.width, travelled.height) <= holdSlop
    }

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
            // The paragraph owns the whole text column, not just its widest line: a hold in the ragged-right gap
            // beside a short line still counts (RDR-1 AC3). The margins outside the column are outside this frame.
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .gesture(hold)
            .onTapGesture { onTap() }
            .accessibilityAction(named: Text("Read from here")) { onReadFromWord(paragraph.firstID) }
        }
    }
}

/// Builds the highlighted attributed string for a paragraph. Renders the REAL
/// source text (punctuation and spacing intact) and applies the highlight to the
/// spoken word's character range — not a reconstruction from stripped word
/// tokens, which dropped all punctuation. Extracted + non-private for testing.
enum AttributedTextBuilder {
    #if DEBUG
    /// Counts calls, so a test can prove how many paragraphs a spoken word re-renders (TASK-032).
    nonisolated(unsafe) static var buildCount = 0
    #endif

    static func build(text: String, tokens: [WordToken], highlightedTokenIndex: Int,
                      settings: ReaderSettings) -> AttributedString {
        #if DEBUG
        buildCount += 1
        #endif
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

/// Where to ask the scroll view to go on each pass of a restore. Each pass measures how far the
/// saved word still is from the top of the page (`error`) and asks for a position that much further.
/// Only the first pass reads the measured page; every later pass adds its error to the last ask.
/// Re-aiming from each fresh measurement instead left the restore about 1.3 lines high (TASK-019).
struct RestoreAim {
    private var request: CGFloat?

    /// The next position to ask for. `probe` is the measured top of the page; `error` is the
    /// signed distance from it to the saved word.
    mutating func next(probe: CGFloat, error: CGFloat) -> CGFloat {
        let r = (request ?? probe) + error
        request = r
        return r
    }
}

/// Where the page is, in content coordinates: paragraph frames and the scroll offset, as measured by
/// the views. Turns the top of the page into a word (to save) and a saved word into how far the page
/// is from where it should be (to restore). Holds measurements only; the word <-> fraction rule is `ScrollPlace`.
@MainActor
final class ScrollPlaceTracker {
    struct Offset: Equatable { var y: CGFloat; var insetTop: CGFloat }

    private var chapter: UUID?
    private var frames: [Int: CGRect] = [:]
    private var offset: Offset?
    private var offsetChapter: UUID?
    private var userPhase = false
    private var previousY: CGFloat?
    /// The reader moved the page by hand since the last report. Programmatic scrolls (restore,
    /// autoscroll) and a tap that moves nothing never set it, so they cannot overwrite the saved place.
    var userMovedPage = false
    var readerTookOver = false
    var debounce: Task<Void, Never>?

    func setFrame(_ frame: CGRect, paragraph: Int, chapter id: UUID) {
        if chapter != id { chapter = id; frames = [:] }
        frames[paragraph] = frame
    }

    func setOffset(_ new: Offset, chapter id: UUID) {
        if offsetChapter != id { offsetChapter = id; previousY = nil }
        if userPhase, let previousY, abs(new.y - previousY) > 0.5 {
            userMovedPage = true
            readerTookOver = true
        }
        previousY = new.y
        offset = new
    }

    func phaseChanged(to phase: ScrollPhase) {
        userPhase = phase == .tracking || phase == .interacting || phase == .decelerating
    }

    /// Content y of the line the top word sits on: the top of the visible page, below any inset.
    func probeY(chapter id: UUID) -> CGFloat? {
        guard offsetChapter == id, let offset else { return nil }
        return offset.y + offset.insetTop
    }

    /// The word at the top of the page: inside the paragraph under the probe line, as a fraction of its
    /// height; in the gap between paragraphs, the next paragraph's first word; above the first, the chapter's first.
    func topWord(chapter id: UUID, paragraphs: [HighlightedTextView.Paragraph]) -> Int? {
        guard chapter == id, let probe = probeY(chapter: id) else { return nil }
        let measured = paragraphs.compactMap { para in frames[para.id].map { (para, $0) } }
            .sorted { $0.1.minY < $1.1.minY }
        let hit = measured.last { $0.1.minY <= probe } ?? measured.first
        guard let (para, frame) = hit else { return nil }
        let fraction = frame.height > 0 ? max(0, min(1, (probe - frame.minY) / frame.height)) : 0
        let inGap = probe > frame.maxY
        if !inGap, let word = ScrollPlace.word(atFraction: fraction, text: para.text, tokens: para.tokens) {
            return word
        }
        let later = paragraphs.drop { $0.id <= para.id }.first { !$0.tokens.isEmpty }
        return later?.firstID ?? paragraphs.last { !$0.tokens.isEmpty }?.lastID
    }

    /// Points the saved word is below (positive) or above (negative) the probe line; nil until both
    /// the paragraph and the offset have been measured for this chapter.
    func offsetError(chapter id: UUID, paragraph: Int, fraction: Double) -> CGFloat? {
        guard chapter == id, let probe = probeY(chapter: id), let frame = frames[paragraph] else { return nil }
        return frame.minY + CGFloat(fraction) * frame.height - probe
    }
}

import Foundation
import SwiftData
import Observation
import UIKit

/// Drives one open book: holds the parsed document, the current chapter, the
/// live highlight position, and orchestrates the speech engine. Also owns
/// autosave — it writes progress back to SwiftData as the reader moves.
@MainActor
@Observable
final class ReadingSession {
    let book: Book
    private let context: ModelContext
    private let library: LibraryStore

    // Parsed content (loaded off the main actor on open).
    private(set) var document: EPUBDocument?
    private(set) var isLoading = true
    private(set) var loadError: String?

    // Position
    private(set) var chapterIndex: Int = 0
    /// The token currently highlighted (spoken or tapped). -1 == none.
    var highlightedTokenIndex: Int = -1

    // Playback
    private(set) var isPlaying = false
    var isAudioMode = false

    /// What the playback pipeline is doing right now, so the UI can show honest
    /// feedback between tapping Play and audio actually starting.
    enum PlaybackPhase: Equatable {
        case idle              // not playing
        case preparingVoice    // HD model still warming up / compiling
        case enriching(Double) // running the prosody LLM pass (0…1 progress)
        case synthesizing      // generating the first audio (neural or apple)
        case playing           // audio is actually coming out

        var isPreparing: Bool {
            switch self {
            case .preparingVoice, .enriching, .synthesizing: true
            default: false
            }
        }
    }
    private(set) var playbackPhase: PlaybackPhase = .idle

    // Presentation (bound to the per-book ReadingProgress, autosaved)
    var speechRate: Double = 1.0
    var voiceGender: VoiceGender = .female
    var usesHDVoice: Bool = false

    // Engine — Apple's AVSpeechSynthesizer (premium neural voices when installed).
    private let appleEngine = AppleSpeechEngine()
    private let enricher = ProsodyEnricher()

    /// Lock-screen / Control Center controls.
    private let nowPlaying = NowPlayingController()

    /// The book's cover as a UIImage for the lock screen, if available.
    var coverArtwork: UIImage? {
        guard let url = book.coverURL, let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// User-facing toggle for natural-sounding enrichment. Default ON: enrichment
    /// now streams per-sentence just ahead of playback (never a blocking whole-
    /// chapter pass) and persists to disk, so it's cheap after the first read.
    var naturalReadingEnabled: Bool = true {
        didSet {
            enricher.mode = naturalReadingEnabled ? .foundationModel : .passthrough
            saveProgress(throttled: true)
        }
    }
    /// Whether to show the natural-reading toggle at all.
    var naturalReadingAvailable: Bool { enricher.isModelAvailable }


    /// The HD path (Kokoro) is retired: its Core ML models crash on current
    /// Apple Silicon (FluidAudio #667 / NaN duration trap). We now deliver quality
    /// through Apple's premium neural voices + prosody instead, so playback always
    /// uses the Apple engine.
    /// Live voice diagnostic for the DEBUG badge: the resolved voice name +
    /// quality, plus how many neural voices are installed. Tells us at a glance
    /// whether the premium voice is actually being used.
    var activeEngineName: String {
        let info = AppleSpeechEngine.voiceInfo(for: voiceGender)
        let neural = AppleSpeechEngine.installedNeuralVoiceCount
        return "\(info?.name ?? "?") · \(info?.qualityLabel ?? "none") · \(neural) neural"
    }

    private var engine: SpeechEngine { appleEngine }

    /// HD toggle is no longer offered.
    var hdVoiceAvailable: Bool { false }

    var currentChapter: Chapter? {
        guard let document, document.chapters.indices.contains(chapterIndex) else { return nil }
        return document.chapters[chapterIndex]
    }
    var chapterCount: Int { document?.chapters.count ?? 0 }

    /// Chapters for the table-of-contents sheet.
    var documentChapters: [Chapter]? { document?.chapters }

    init(book: Book, context: ModelContext, library: LibraryStore) {
        self.book = book
        self.context = context
        self.library = library
        // Restore saved presentation + position.
        if let p = book.progress {
            chapterIndex = p.chapterIndex
            highlightedTokenIndex = p.wordIndex
            speechRate = p.speechRate
            voiceGender = VoiceGender(rawValue: p.voiceGender) ?? .female
            usesHDVoice = p.usesHDVoice
        } else {
            speechRate = library.defaultSpeechRate
            voiceGender = VoiceGender(rawValue: library.defaultVoiceGender) ?? .female
            usesHDVoice = library.preferHDVoice
        }
        // Streaming prosody is ON by default when the model is available; the
        // per-sentence, disk-cached pipeline means it never blocks playback.
        let modelReady = enricher.isModelAvailable
        enricher.mode = modelReady ? .foundationModel : .passthrough
        naturalReadingEnabled = modelReady
        // Share the SAME prosody store the background pass uses for this book, so
        // its writes are visible here and vice-versa.
        enricher.store = library.prosodyPass.store(for: book.id)
        enricher.lexicon = library.pronunciation
        appleEngine.enricher = enricher
        // Snapshot the pronunciation corrections into the engine (AVSpeech ignores
        // SSML <sub>, so corrections are applied as spoken-text substitution).
        appleEngine.pronunciationEntries = library.pronunciation.entries
        // Prioritize this book in the background pass and pause other books' baking.
        library.prosodyPass.activeReadingBookID = book.id
        wireEngines()
        nowPlaying.attach(to: self)
    }

    private func wireEngines() {
        let onWord: (SpokenWord) -> Void = { [weak self] spoken in
            guard let self else { return }
            self.highlightedTokenIndex = spoken.tokenIndex
            self.saveProgress(throttled: true)
        }
        let onFinish: () -> Void = { [weak self] in
            self?.advanceChapterAfterSpeech()
        }
        // Real audio started — the "preparing" phase is over.
        let onBegin: () -> Void = { [weak self] in
            guard let self, self.isPlaying else { return }
            self.playbackPhase = .playing
        }
        appleEngine.onWord = onWord
        appleEngine.onFinishChapter = onFinish
        appleEngine.onDidBeginAudio = onBegin

        appleEngine.onFailure = { [weak self] reason in
            Log.reader.error("Apple engine failed: \(reason, privacy: .public)")
            self?.isPlaying = false
            self?.playbackPhase = .idle
            self?.playbackError = reason
        }
    }

    /// User-visible playback error (nil when fine). Shown transiently in the reader.
    var playbackError: String?
    /// The exact text handed to the engine for the current play, so a fallback can
    /// resume the same content.
    private var pendingText: String?

    // MARK: Loading

    func load() async {
        isLoading = true
        loadError = nil
        let url = book.storedURL
        do {
            let doc = try await Task.detached(priority: .userInitiated) {
                try EPUBParser.parse(url: url)
            }.value
            self.document = doc
            self.book.chapterCount = doc.chapters.count
            if !doc.chapters.indices.contains(chapterIndex) { chapterIndex = 0 }
            self.book.lastOpenedAt = .now
            try? context.save()
        } catch {
            self.loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        isLoading = false
    }

    /// Warm-up is a no-op now that we use Apple's engine (no model to compile).
    /// Kept so callers don't change.
    func prewarm() async {}

    // MARK: Playback

    /// True when playback was paused mid-chapter and can be resumed exactly where
    /// it stopped (buffered audio intact). Cleared by anything that invalidates
    /// the buffer — chapter change, voice/rate change, or a seek.
    private var isPaused = false

    func togglePlay() {
        if isPlaying {
            pause()
        } else if isPaused {
            resume()
        } else {
            play()
        }
    }

    /// Resume from exactly where pause() halted — no re-synthesis, no repeated
    /// word, no re-running enrichment.
    private func resume() {
        isPaused = false
        isPlaying = true
        playbackPhase = .playing
        engine.resume()
        nowPlaying.refresh()
    }

    func play() {
        isPaused = false
        guard let chapter = currentChapter else {
            Log.reader.error("play() with no current chapter (index=\(self.chapterIndex))")
            return
        }
        isAudioMode = true
        isPlaying = true
        playbackError = nil
        let startToken = max(0, highlightedTokenIndex)
        playbackPhase = .synthesizing
        Log.reader.notice("""
            play() ch=\(self.chapterIndex) startToken=\(startToken) Apple \
            words=\(chapter.words.count) rate=\(self.speechRate) voice=\(self.voiceGender.rawValue, privacy: .public)
            """)
        // Speak IMMEDIATELY with the chapter text as written. Prosody enrichment
        // is far too slow (seconds per paragraph) to gate playback on, so it must
        // never sit between the tap and the first word. When enabled, enrichment
        // is applied to upcoming text in the background — it never blocks here.
        pendingText = chapter.plainText
        appleEngine.dialogueVoice = DialogueVoicePreference.isEnabled
            ? SpeechTuning.resolveDialogueVoice(
                identifier: DialogueVoicePreference.identifier, bookLanguage: bookLanguage,
                narrator: SpeechTuning.resolveVoice(for: voiceGender))
            : nil
        engine.speak(text: chapter.plainText, tokens: chapter.words,
                     from: startToken, rate: speechRate, gender: voiceGender)
        nowPlaying.refresh()
    }

    func pause() {
        isPlaying = false
        isPaused = true          // resumable — buffered audio stays intact
        playbackPhase = .idle
        engine.pause()
        saveProgress(throttled: false)
        nowPlaying.refresh()
        flushProsody()
    }

    func stopAudio() {
        isPlaying = false
        isPaused = false
        playbackPhase = .idle
        engine.stop()
        engine.deactivateAudioSession()
        saveProgress(throttled: false)
        nowPlaying.detach()
        flushProsody()
        // Release priority so the background pass resumes other books.
        if library.prosodyPass.activeReadingBookID == book.id {
            library.prosodyPass.activeReadingBookID = nil
        }
    }

    /// Persist any pending prosody enrichment to disk. Call on pause/stop/close
    /// and background so a completed pass is never lost (writes are otherwise
    /// throttled to ≤1/sec and could drop the tail on exit).
    func flushProsody() {
        if let store = enricher.store {
            Task { await store.flush() }
        }
    }

    /// Speed changes mid-read: restart cleanly from the current word so the new
    /// rate takes effect immediately (AVSpeech can't retune a live utterance).
    /// A change also invalidates any paused buffer so resume replays at the new
    /// rate rather than continuing the stale one.
    func setSpeechRate(_ rate: Double) {
        speechRate = rate
        saveProgress(throttled: true)
        isPaused = false
        if isPlaying {
            engine.stop()
            play()
        } else {
            engine.stop()   // drop stale buffered audio queued at the old rate
        }
    }

    /// The book's declared language, for ordering the voice picker and picking the dialogue voice.
    var bookLanguage: String? { document?.language }

    /// The dialogue-voice setting changed: apply it now if playing (restart from the current word).
    func dialogueVoiceSettingChanged() {
        if isPlaying { engine.stop(); play() }
    }

    func setVoice(_ gender: VoiceGender) {
        voiceGender = gender
        saveProgress(throttled: true)
        isPaused = false
        if isPlaying { engine.stop(); play() }
        else { engine.stop() }
    }

    // MARK: Navigation

    func goToChapter(_ index: Int) {
        guard document?.chapters.indices.contains(index) == true else { return }
        engine.stop()
        isPaused = false          // new chapter → the paused buffer is stale
        chapterIndex = index
        highlightedTokenIndex = 0
        saveProgress(throttled: false)
        if isPlaying { play() } else { nowPlaying.refresh() }
    }

    func nextChapter() { goToChapter(chapterIndex + 1) }
    func previousChapter() { goToChapter(chapterIndex - 1) }

    /// Tapping a word (or a ±15s lock-screen skip) jumps the read to that point.
    /// Clamped to the current chapter so a skip past the end doesn't silently
    /// finish the chapter and teleport to the next one.
    func seekToWord(_ tokenIndex: Int) {
        let maxIndex = max(0, (currentChapter?.words.count ?? 1) - 1)
        highlightedTokenIndex = min(max(0, tokenIndex), maxIndex)
        saveProgress(throttled: false)
        isPaused = false          // seeking invalidates the paused position
        if isPlaying { engine.stop(); play() }
    }

    private func advanceChapterAfterSpeech() {
        if chapterIndex + 1 < chapterCount {
            chapterIndex += 1
            highlightedTokenIndex = 0
            saveProgress(throttled: false)
            if isPlaying { play() }
        } else {
            isPlaying = false               // reached the end of the book
            playbackPhase = .idle
            saveProgress(throttled: false)
        }
    }

    // MARK: Autosave

    private var lastSave = Date.distantPast

    /// Persist position + presentation. Throttled saves (fired per spoken word)
    /// coalesce to at most one write/second; unthrottled saves (page turns,
    /// pauses) always write immediately.
    func saveProgress(throttled: Bool) {
        if throttled, Date.now.timeIntervalSince(lastSave) < 1.0 { return }
        lastSave = .now

        let progress = book.progress ?? {
            let p = ReadingProgress(book: book)
            book.progress = p
            context.insert(p)
            return p
        }()
        progress.chapterIndex = chapterIndex
        progress.wordIndex = max(0, highlightedTokenIndex)
        progress.speechRate = speechRate
        progress.voiceGender = voiceGender.rawValue
        progress.usesHDVoice = usesHDVoice
        progress.fractionComplete = computeFraction()
        progress.updatedAt = .now
        try? context.save()
        // Keep the lock-screen progress in step (coalesced to ≤1/sec here).
        if isPlaying { nowPlaying.refresh() }
    }

    private func computeFraction() -> Double {
        guard chapterCount > 0 else { return 0 }
        let perChapter = 1.0 / Double(chapterCount)
        let within: Double
        if let chapter = currentChapter, !chapter.words.isEmpty {
            within = Double(max(0, highlightedTokenIndex)) / Double(chapter.words.count)
        } else { within = 0 }
        return min(1.0, perChapter * (Double(chapterIndex) + within))
    }
}

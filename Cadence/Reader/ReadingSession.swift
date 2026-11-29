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
    /// Re-pointed by `rebind(to:)` when the library store is swapped under an open session.
    private(set) var book: Book
    /// The open book's title as the current store has it. The reader's top bar reads this, not the
    /// `Book` it was opened with, which belongs to the discarded store after a swap.
    var title: String { book.title }
    private var context: ModelContext
    /// The store was swapped and this book is not in the new one: nothing is written anywhere.
    private var storeLost = false
    private let library: LibraryStore

    // Parsed content (loaded off the main actor on open).
    private(set) var document: EPUBDocument?
    private(set) var isLoading = true
    private(set) var loadError: String?

    // Position
    private(set) var chapterIndex: Int = 0 { didSet { publishReadingPosition() } }
    /// The token currently highlighted (spoken or tapped). -1 == none.
    var highlightedTokenIndex: Int = -1 { didSet { publishReadingPosition() } }

    // Playback
    private(set) var isPlaying = false { didSet { publishPlaybackLoad() } }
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

    // Engine — Apple's AVSpeechSynthesizer (premium neural voices when installed).
    let appleEngine: AppleSpeechEngine
    private let enricher = ProsodyEnricher()

    /// Lock-screen / Control Center controls.
    private let nowPlaying = NowPlayingController()

    /// Call / Siri / alarm interruptions and lost headphones, for either engine.
    private let audioEvents: AudioSessionEventMonitor
    /// Builds the HD engine on first use. Production passes nil (real models, real audio
    /// output); tests inject a stub-backed engine.
    private let hdEngineFactory: ((HDVoiceModelStore) -> PocketSpeechEngine)?
    /// True only while the current pause was caused by an interruption, so that its end
    /// resumes narration and a pause the listener chose never resumes by itself.
    private var pausedByInterruption = false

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


    /// Live voice diagnostic for the DEBUG badge: the engine actually speaking. "HD (Pocket)" while HD
    /// is; otherwise the Apple voice's resolved name + quality and how many neural voices are installed,
    /// marked "· HD fell back" once HD failed this session. Tells us at a glance which voice we are
    /// hearing, and whether the premium voice is actually being used.
    var activeEngineName: String {
        if hdEngine != nil, currentEngine === hdEngine { return "HD (Pocket)" }
        let info = AppleSpeechEngine.voiceInfo(for: voiceGender)
        let neural = AppleSpeechEngine.installedNeuralVoiceCount
        let apple = "\(info?.name ?? "?") · \(info?.qualityLabel ?? "none") · \(neural) neural"
        return hdFellBack ? "\(apple) · HD fell back" : apple
    }

    // MARK: HD Voice (default engine, Apple until the model is installed)
    //
    // HD is chosen per `play()` (never mid-utterance) when it is on, installed and has not
    // failed. With it off, not yet installed, or after a failure the session is exactly the
    // Apple path. A model that finishes installing while Apple is narrating is loaded in the
    // background and taken over at the next sentence boundary (`handleAppleSentenceBoundary`)
    // or chapter boundary (`play()`), never mid-sentence. Any HD failure drops the session
    // back to Apple from the highlighted word instead of going silent.

    /// Models on disk + download state. The app-wide store, shared with the settings sheet
    /// and the automatic downloader, so an install that finishes mid-read is seen here.
    let hdStore: HDVoiceModelStore
    private let hdSettings: HDVoiceSettings
    private let hdDownloader: HDVoiceAutoDownloader
    /// Built on first use; nil until HD is actually played.
    private var hdEngine: PocketSpeechEngine?
    /// Set when HD failed in a way a retry will not fix (see `HDRecoveryPolicy`); cleared when the
    /// user switches HD back on. A transient failure leaves it false and re-arms the handover instead.
    private var hdFellBack = false
    private var hdRecovery = HDRecoveryPolicy()
    /// HD has produced sound at some point since the session started or the user last switched it
    /// on. A failure before that is a voice that cannot work; after it, a failure is a hiccup.
    private var hdHasSpoken = false
    /// HD is on but the model was not installed when Apple was chosen. Apple keeps the book
    /// until the HD models are loaded (`PocketSpeechEngine.isWarm`), so the handover never waits
    /// on a cold model load in the middle of a listen.
    private var appleCoversUntilHDWarm = false
    /// The engine serving the current/last `play()`. All transport calls go here.
    private var currentEngine: SpeechEngine { didSet { publishPlaybackLoad() } }

    /// Mirror of the persisted switch so the settings UI updates. Use `setHDVoiceEnabled`.
    private(set) var hdVoiceEnabled: Bool
    /// Why HD is off or fell back (crash sentinel or runtime failure), for the settings sheet.
    private(set) var hdNotice: String?

    private var engine: SpeechEngine { currentEngine }

    /// Tell the narration pass where the reader is, so it bakes the sentences about to be
    /// spoken before the ones behind them. Every path that moves the reader (spoken words,
    /// taps, chapter changes) goes through the two `didSet`s that call this.
    private func publishReadingPosition() {
        library.prosodyPass.readingPosition = .init(chapter: chapterIndex, token: max(0, highlightedTokenIndex))
    }

    /// Tell the narration pass whether the HD voice is speaking, so it yields the device to
    /// audio. Apple's engine is light enough to share the device with the bake.
    private func publishPlaybackLoad() {
        library.prosodyPass.isAudioPlaying = isPlaying
        library.prosodyPass.isHDSynthesisActive = isPlaying && currentEngine === hdEngine && hdEngine != nil
    }

    private var shouldUseHD: Bool {
        hdSettings.isEnabled && hdStore.isInstalled && !hdFellBack
    }

    func setHDVoiceEnabled(_ enabled: Bool) {
        // The one switch (shared with the library settings screen): writes it, clears stale notices,
        // stops a download nobody is waiting for, or starts one if the model is missing.
        hdDownloader.setHDEnabled(enabled)
        hdVoiceEnabled = enabled
        if enabled { hdFellBack = false; hdHasSpoken = false; hdRecovery.reset() }
        hdNotice = enabled ? nil : hdNotice
        if !enabled { appleCoversUntilHDWarm = false }
        restartIfEngineChanges()
    }

    /// Remove the downloaded models. Playback continues on Apple if HD was active.
    func deleteHDVoice() {
        let wasHD = currentEngine === hdEngine && hdEngine != nil
        if wasHD {
            // Apple takes over next and re-activates the session itself.
            hdEngine?.deactivateAudioSession()
        } else {
            // Apple may be speaking right now: free the models but leave the session alone.
            hdEngine?.releaseModels()
        }
        hdStore.delete()
        hdSettings.isAutoDownloadPaused = true   // deleting is a decision: do not fetch it again by itself
        if wasHD {
            currentEngine = appleEngine
            isPaused = false
            if isPlaying { play() }
        }
    }

    /// The user flipped HD while this session is open: stop the old engine and, if
    /// audio was running, continue from the same word on whichever engine now applies.
    private func restartIfEngineChanges() {
        let usesHD = currentEngine === hdEngine && hdEngine != nil
        // Turning HD on with the models already installed takes over at once (the user asked);
        // an install arriving by itself is handled at a boundary instead.
        guard usesHD != shouldUseHD else { return }
        currentEngine.stop()
        isPaused = false
        if isPlaying { play() }
    }

    private func selectEngine() -> SpeechEngine {
        guard shouldUseHD else {
            // HD is wanted but still downloading: Apple narrates and the handover is armed.
            if hdSettings.isEnabled, !hdFellBack, !hdStore.isInstalled { appleCoversUntilHDWarm = true }
            return appleEngine
        }
        let hd = hdEngineInstance()
        if appleCoversUntilHDWarm, !hd.isWarm {
            hd.warmUp()                  // load in the background; the next boundary tries again
            return appleEngine
        }
        appleCoversUntilHDWarm = false
        return hd
    }

    private func hdEngineInstance() -> PocketSpeechEngine {
        if let hdEngine { return hdEngine }
        let hd = hdEngineFactory?(hdStore) ?? PocketSpeechEngine(
            synthesizer: FluidPocketSynthesizer(directory: hdStore.rootDirectory, settings: hdSettings),
            aligner: SpeechAnalyzerWordAligner(),
            output: AVAudioEngineHDOutput())
        hd.pronunciationEntries = library.pronunciation.entries
        wire(hd)
        hdEngine = hd
        return hd
    }

    /// HD is audibly speaking. After a recovery that retires the failure warning, in this session
    /// and in the persisted record a new session would read it back from.
    private func hdDidBeginAudio() {
        hdHasSpoken = true
        hdNotice = nil
        hdSettings.lastFailure = nil
    }

    /// Apple just finished a sentence and the next one starts at `nextToken`. If the HD model has
    /// arrived, hand over here: loading happens in the background first (Apple keeps talking), and
    /// once loaded the next boundary switches. The cost is HD's first-sentence synthesis time as a
    /// short gap, never a cut mid-sentence.
    private func handleAppleSentenceBoundary(nextToken: Int) {
        guard isPlaying, currentEngine === appleEngine, shouldUseHD else { return }
        let hd = hdEngineInstance()
        guard hd.isWarm else { hd.warmUp(); return }
        NarrationTrace.shared.record("handover to HD at token \(nextToken)")
        highlightedTokenIndex = nextToken
        play()                           // selectEngine now returns HD; play() stops Apple first
    }

    /// HD gave up (load/synthesis error, timeout, bad audio, output lost). Remember why and carry
    /// on with Apple from the word the reader is on. Never silence. Whether HD is written off for
    /// the session or comes back at a sentence boundary is `HDRecoveryPolicy`'s call.
    private func handleHDFailure(_ reason: String) {
        Log.reader.error("HD engine failed, falling back to Apple: \(reason, privacy: .public)")
        // A late failure (an engine winding down after the user switched HD off) is not news: the
        // user already chose Apple, so it must neither raise the warning nor persist into the next session.
        let stillWanted = hdSettings.isEnabled
        if stillWanted {
            hdSettings.lastFailure = reason
            hdNotice = reason
        }
        // A retry that fails before it has spoken again is still a hiccup once HD has spoken at all:
        // the policy's budget decides, not how far this particular run got.
        let verdict = hdRecovery.record(deliveredAudio: hdHasSpoken)
        hdFellBack = verdict == .stayOnApple
        // On a retry Apple covers until HD has reloaded; the existing boundary handover brings HD back.
        appleCoversUntilHDWarm = stillWanted && verdict == .retry
        NarrationTrace.shared.record(verdict == .retry ? "hd failure: retry at next boundary" : "hd failure: staying on Apple")
        guard currentEngine === hdEngine else {
            // HD failed while warming up in the background and Apple is still narrating: free the
            // models but leave the audio session (and the sentence in progress) alone.
            hdEngine?.releaseModels()
            return
        }
        hdEngine?.deactivateAudioSession()   // stops HD and frees its models
        currentEngine = appleEngine
        isPaused = false
        if isPlaying { play() }
    }

    var currentChapter: Chapter? {
        guard let document, document.chapters.indices.contains(chapterIndex) else { return nil }
        return document.chapters[chapterIndex]
    }
    var chapterCount: Int { document?.chapters.count ?? 0 }

    /// Chapters for the table-of-contents sheet.
    var documentChapters: [Chapter]? { document?.chapters }

    init(book: Book, context: ModelContext, library: LibraryStore,
         notificationCenter: NotificationCenter = .default,
         hdStore: HDVoiceModelStore = .shared,
         hdSettings: HDVoiceSettings = HDVoiceSettings(),
         hdDownloader: HDVoiceAutoDownloader = .shared,
         hdEngineFactory: ((HDVoiceModelStore) -> PocketSpeechEngine)? = nil,
         appleEngine: AppleSpeechEngine = AppleSpeechEngine()) {
        self.book = book
        self.appleEngine = appleEngine
        self.hdStore = hdStore
        self.hdSettings = hdSettings
        self.hdDownloader = hdDownloader
        hdStore.refresh()
        self.audioEvents = AudioSessionEventMonitor(center: notificationCenter)
        self.hdEngineFactory = hdEngineFactory
        self.context = context
        self.library = library
        self.currentEngine = appleEngine
        self.hdVoiceEnabled = hdSettings.isEnabled
        self.hdNotice = hdSettings.autoDisabledReason ?? hdSettings.lastFailure
        // Restore saved presentation + position.
        if let p = book.progress {
            chapterIndex = p.chapterIndex
            highlightedTokenIndex = p.wordIndex
            speechRate = SpeechTuning.snappedSpeed(p.speechRate)
            voiceGender = VoiceGender(rawValue: p.voiceGender) ?? .female
        } else {
            speechRate = SpeechTuning.snappedSpeed(library.defaultSpeechRate)
            voiceGender = VoiceGender(rawValue: library.defaultVoiceGender) ?? .female
        }
        // Streaming prosody is ON by default when the model is available; the
        // per-sentence, disk-cached pipeline means it never blocks playback.
        let modelReady = enricher.isModelAvailable
        enricher.mode = modelReady ? .foundationModel : .passthrough
        naturalReadingEnabled = modelReady
        // Share the SAME prosody store the background pass uses for this book, so
        // its writes are visible here and vice-versa.
        enricher.store = library.prosodyPass.store(for: book.id)
        enricher.allowsGeneration = { [pass = library.prosodyPass] in pass.isPreparationEnabled }
        enricher.lexicon = library.pronunciation
        appleEngine.enricher = enricher
        // Snapshot the pronunciation corrections into the engine (AVSpeech ignores
        // SSML <sub>, so corrections are applied as spoken-text substitution).
        appleEngine.pronunciationEntries = library.pronunciation.entries
        // Prioritize this book in the background pass and pause other books' baking.
        library.prosodyPass.activeReadingBookID = book.id
        publishReadingPosition()
        wireEngines()
        audioEvents.onEvent = { [weak self] in self?.handleAudioSessionEvent($0) }
        nowPlaying.attach(to: self)
    }

    // MARK: Interruptions and route changes
    //
    // These are not HD failures, so nothing here touches `hdFellBack` or
    // `handleHDFailure`: a phone call must never make the HD voice give up.

    func handleAudioSessionEvent(_ event: AudioSessionEventMonitor.Event) {
        switch event {
        case .interruptionBegan:
            if playbackPhase.isPreparing {
                cancelPrepare()          // nothing is audible yet; the listener taps Play again
            } else if isPlaying {
                pause()
                pausedByInterruption = true
            }
        case .interruptionEnded(let shouldResume):
            let resumeAsBefore = pausedByInterruption && shouldResume && isPaused
            pausedByInterruption = false
            if resumeAsBefore { resume() }
        case .routeLost:
            // Pause, and never resume on its own, even if a call was also in progress.
            pausedByInterruption = false
            if isPlaying { pause() }
        }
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
        wireCallbacks = (onWord, onFinish, onBegin)
        wire(appleEngine)
        appleEngine.onSentenceFinished = { [weak self] next in self?.handleAppleSentenceBoundary(nextToken: next) }

        appleEngine.onFailure = { [weak self] reason in
            Log.reader.error("Apple engine failed: \(reason, privacy: .public)")
            self?.isPlaying = false
            self?.playbackPhase = .idle
            self?.playbackError = reason
        }
    }

    /// Shared highlight/finish/begin callbacks, applied to every engine.
    private var wireCallbacks: (word: (SpokenWord) -> Void, finish: () -> Void, begin: () -> Void)?

    private func wire(_ target: SpeechEngine) {
        guard let cb = wireCallbacks else { return }
        target.onWord = cb.word
        target.onFinishChapter = cb.finish
        target.onDidBeginAudio = cb.begin
        if target is PocketSpeechEngine {
            target.onDidBeginAudio = { [weak self] in
                cb.begin()
                self?.hdDidBeginAudio()
            }
            target.onFailure = { [weak self] reason in self?.handleHDFailure(reason) }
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
        // Books saved before the extraction fixes hold positions into the OLD text: rebuild that text
        // once and move the saved places onto the new one (PositionMigration).
        let marker = PositionMigration.Marker.standard
        let migrationSource = marker.migrationSource(bookID: book.id, addedAt: book.addedAt)
        let migrating = migrationSource != nil
        let hasPlace = book.progress != nil || !book.bookmarks.isEmpty
        do {
            let (doc, legacy) = try await Task.detached(priority: .userInitiated) {
                let doc = try EPUBParser.parse(url: url)
                let legacy = (hasPlace ? migrationSource : nil).map { PositionMigration.legacyChapters(url: url, version: $0) } ?? []
                return (doc, legacy)
            }.value
            self.document = doc
            if !isReadOnly { self.book.chapterCount = doc.chapters.count }
            // A read-only stand-in store must not be written to, and migration saves the moved positions
            // and marks the book migrated, so it waits for a writable open.
            if migrating && !isReadOnly {
                if hasPlace {
                    switch PositionMigration.migrate(book: book, legacy: legacy, new: doc.chapters.map(ChapterWords.init),
                                                     context: context, marker: marker) {
                    case .success(let position):
                        if let position {
                            chapterIndex = position.chapter
                            highlightedTokenIndex = position.word
                        }
                    case .failure(let error):
                        // Not marked migrated: the next open tries again from the untouched positions.
                        Log.reader.error("Position migration failed: \(error.localizedDescription, privacy: .public)")
                    }
                } else {
                    // Nothing saved to move; later saves are in the new coordinates.
                    marker.markMigrated(bookID: book.id)
                }
            }
            if !doc.chapters.indices.contains(chapterIndex) {
                chapterIndex = 0
                highlightedTokenIndex = 0   // the saved word belonged to a chapter that is gone
            }
            // A saved word past the end of its chapter (the book changed, or a bad save) would
            // make the engine finish the chapter instantly and skip it.
            if highlightedTokenIndex >= 0 {
                highlightedTokenIndex = ReadingPosition.clampedWordIndex(
                    highlightedTokenIndex, wordCount: doc.chapters[chapterIndex].words.count)
            }
            if !isReadOnly {
                self.book.lastOpenedAt = .now
                try? context.save()
            }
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
    private(set) var isPaused = false { didSet { if !isPaused { pausedByInterruption = false } } }

    func togglePlay() {
        if playbackPhase.isPreparing {
            cancelPrepare()          // the centre button is "cancel" while audio is being prepared
        } else if isPlaying {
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
        library.prosodyPass.activeReadingBookID = book.id   // released at the end of a book
        publishReadingPosition()
        let startToken = max(0, highlightedTokenIndex)
        // Pick the engine for this play. A switch stops the previous one first so
        // two engines never talk at once.
        let chosen = selectEngine()
        if chosen !== currentEngine { currentEngine.stop() }
        currentEngine = chosen
        playbackPhase = chosen === appleEngine ? .synthesizing : .preparingVoice
        Log.reader.notice("""
            play() ch=\(self.chapterIndex) startToken=\(startToken) \(chosen === self.appleEngine ? "Apple" : "HD") \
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
        guard isPlaying else { return }       // pausing while idle must change nothing
        isPlaying = false
        isPaused = true          // resumable — buffered audio stays intact
        playbackPhase = .idle
        engine.pause()
        saveProgress(throttled: false)
        nowPlaying.refresh()
        flushProsody()
    }

    /// Lock-screen / AirPods Play: continue from the paused position without
    /// re-synthesizing, or start from the current word when nothing was playing.
    func remotePlay() {
        if isPlaying { return }
        if isPaused { resume() } else { play() }
    }

    /// Lock-screen / AirPods Pause. A no-op while idle.
    func remotePause() {
        if playbackPhase.isPreparing { cancelPrepare() } else { pause() }
    }

    /// Give up on a prepare that is not producing audio (a hung HD model load, a slow
    /// first synthesis). Stops the engine and returns to idle; lock-screen controls stay.
    func cancelPrepare() {
        guard playbackPhase.isPreparing else { return }
        isPlaying = false
        isPaused = false
        playbackPhase = .idle
        engine.stop()
        nowPlaying.refresh()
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
        releaseProsodyPriority()
    }

    /// Release priority so the background pass resumes other books.
    private func releaseProsodyPriority() {
        if library.prosodyPass.activeReadingBookID == book.id {
            library.prosodyPass.activeReadingBookID = nil
            library.prosodyPass.readingPosition = nil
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
        speechRate = SpeechTuning.snappedSpeed(rate)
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
        // TASK-029: says whether a chapter control's tap reached here and whether it was refused.
        NarrationTrace.shared.record("goToChapter from=\(chapterIndex) to=\(index) count=\(chapterCount)")
        guard document?.chapters.indices.contains(index) == true else {
            NarrationTrace.shared.record("goToChapter refused: \(index) outside 0..<\(chapterCount)")
            return
        }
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
        highlightedTokenIndex = ReadingPosition.clampedWordIndex(
            tokenIndex, wordCount: currentChapter?.words.count ?? 0)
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
            isPaused = false
            playbackPhase = .idle
            saveProgress(throttled: false)
            nowPlaying.clear()
            engine.deactivateAudioSession()
            flushProsody()
            releaseProsodyPriority()
        }
    }

    // MARK: Autosave

    private var lastSave = Date.distantPast

    /// True while the library is the read-only stand-in; position and settings are not being saved.
    var isReadOnly: Bool { library.access.isReadOnly || storeLost }
    /// What the reader tells the user while the library is locked; nil otherwise.
    var readOnlyNotice: String? { library.access.isReadOnly ? LibraryWriteAccess.readOnlyReaderNotice : nil }

    /// The library store was replaced (the read-only stand-in gave way to the real one) while this
    /// session was open. The open book and the context must be the new store's, or every save from
    /// here on lands in the discarded store and the "will save again" promise is false.
    /// Returns false, and stops all writes, when the new store does not have this book.
    @discardableResult
    func rebind(to newContext: ModelContext) -> Bool {
        let id = book.id
        var descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        do {
            guard let found = try newContext.fetch(descriptor).first else {
                Log.reader.error("Store swap: the open book is not in the new library; reader stops saving")
                storeLost = true
                return false
            }
            book = found
            context = newContext
            storeLost = false
            return true
        } catch {
            Log.reader.error("Store swap: could not look up the open book: \(error.localizedDescription, privacy: .public)")
            storeLost = true
            return false
        }
    }

    /// Persist position + presentation. Throttled saves (fired per spoken word)
    /// coalesce to at most one write/second; unthrottled saves (page turns,
    /// pauses) always write immediately.
    func saveProgress(throttled: Bool) {
        // The stand-in library is read-only: nothing is written (a write would be thrown away when
        // the real library opens). The reader shows `readOnlyNotice` so this is never silent.
        guard !isReadOnly else { return }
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
        progress.fractionComplete = computeFraction()
        progress.updatedAt = .now
        try? context.save()
        // Keep the lock-screen progress in step (coalesced to ≤1/sec here).
        if isPlaying { nowPlaying.refresh() }
    }

    /// The reader scrolled while narration is stopped: remember the top visible word, so closing
    /// the book keeps the place and Play resumes from it. While playing, the spoken word owns the position.
    /// A scroll is the latest action, so it also drops a paused buffer: Play starts at the scrolled word,
    /// not at the stale spot narration was paused on (same rule as `seekToWord`).
    func noteSilentScroll(toWord word: Int) {
        guard !isPlaying else { return }
        isPaused = false
        highlightedTokenIndex = ReadingPosition.clampedWordIndex(word, wordCount: currentChapter?.words.count ?? 0)
        saveProgress(throttled: false)
    }

    private func computeFraction() -> Double {
        ReadingPosition.fraction(chapterIndex: chapterIndex, chapterCount: chapterCount,
                                 wordIndex: highlightedTokenIndex,
                                 wordCount: currentChapter?.words.count ?? 0)
    }
}

#if DEBUG
extension ReadingSession {
    var remoteDiagState: String {
        let engineKind: String
        let keepAlive: String
        if let apple = currentEngine as? AppleSpeechEngine {
            engineKind = "apple"
            keepAlive = "wanted=\(apple.keepAlive.isWanted) running=\(apple.keepAlive.diagnosticsBackendRunning)"
        } else {
            engineKind = "hd"
            keepAlive = "n/a"
        }
        return "session isPlaying=\(isPlaying) isPaused=\(isPaused) phase=\(playbackPhase) engine=\(engineKind) keepAlive[\(keepAlive)] word=\(highlightedTokenIndex)"
    }
}
#endif

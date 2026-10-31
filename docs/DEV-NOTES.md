# Cadence dev notes

Moved from CLAUDE.md (token audit 2026-10-11).

## Build
- `xcodegen generate` regenerates the project. **Do not** hand-edit `Cadence.xcodeproj`.
- Build: `xcodebuild -project Cadence.xcodeproj -scheme Cadence -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build`
- Test: same with `test` against a booted sim id. 112 tests currently green (2026-10-31).

## Architecture (key seams)
- `SpeechEngine` protocol → `AppleSpeechEngine` (default, word-boundary highlight via `willSpeakRangeOfSpeechString`) + `PocketSpeechEngine` (opt-in HD, default OFF; see HD Voice). Reader talks only to the protocol.
- `ProsodyEnricher` → on-device Foundation Models call, gated by `ProsodyGuard` (pure, exhaustively tested). **Guardrail: the model may only insert allowed SSML markup; every word must be preserved or the enrichment is discarded and the original is spoken.** This is safety-critical — never weaken it without adding tests.
- `ReadingSession` owns position + presentation + autosave (throttled per spoken word, immediate on page turns/pauses).
- EPUB stack is dependency-free: `ZipArchive` (Compression framework) → `EPUBParser` → `XMLScan`/`HTMLText` → `Tokenizer`.
- Share-in ("Copy to Cadence" from Messages/Mail/Files) via `CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace` in `Info.plist` (kept out of XcodeGen regen).

## Streaming prosody (the core feature — default ON)
- **Architecture:** speak now, enrich just-ahead. `AppleSpeechEngine` speaks the chapter as a QUEUE of per-sentence `AVSpeechUtterance`s. A background producer (`fillBuffer`) enriches sentences with SSML `lookAhead` (3) ahead of playback — like buffering a video stream. First sentence races a 1.5s enrichment deadline then speaks plain, so first-audio is ~1s.
- **Highlighting across SSML:** verified fact — `willSpeakRangeOfSpeechString` reports ranges against the utterance's STRIPPED text. Each utterance carries its sentence's `baseTokenIndex`; `globalToken(forNSRange:in:)` maps local range → global token. Word highlight survives SSML.
- **Enrichment:** `ProsodyEnricher.enrichSentence` — one Foundation Model call per sentence, `<speak>`-wrapped SSML, verified by `ProsodyGuard` (unchanged safety core). On failure/disable, speaks plain `<speak>`-wrapped text.
- **Persistence:** `ProsodyStore` (actor) caches verified SSML per book at `<App Support>/Cadence/Prosody/<bookID>.json`, keyed by SHA256 of sentence text. A completed pass survives relaunch and never recomputes — the "buffer once, keep forever" half.
- **Default ON** when `enricher.isModelAvailable` (iOS 26+ Foundation Models). Sim/unsupported → passthrough, instant plain playback.
- The Kokoro engine and its bundled models were removed. FluidAudio is back only as the pinned runtime for the opt-in Pocket TTS HD engine (see HD Voice). Apple `AVSpeechSynthesizer` (premium neural voice when installed) is the default and only engine unless the user opts in.

## Pause gap and soft voice (2026-10-31)
- **Pauses come from the text, not the model.** `PauseShaper` is the one home for pause timing. The model may add emphasis only; any `<break>` it emits is dropped (an explicit break replaces the engine's own ~210 ms comma pause, which made commas worse). Commas and periods use the engine's natural pause. Semicolon/colon 330 ms, ellipsis 420 ms, and a 160 ms breath before a clause opener in a run of 14+ words are added as breaks.
- **Between sentences:** the gap is each utterance's `postUtteranceDelay` (`PauseShaper.Boundary`): sentence ~0.55 s total, paragraph ~0.80 s, scene break ~1.20 s, none (a fragment with no terminal punctuation and no blank line) 0. The engine already ends each sentence with about 200 ms of its own silence; the delay is the target minus that.
- **Chunker:** a title abbreviation (Mr., Dr., St.) or a lowercase continuation never ends a sentence, and a said-tag after `?`/`!` stays with its quote. Blank lines are paragraph breaks; a dinkus or rule is a scene break and is never spoken.
- **Soft voice:** `SpeechTuning.Params.standard` sets a `<prosody pitch="-10%">` wrapper (f0 about 5% lower, slightly darker). Do not add `<prosody volume>`: it stops `speak()` delivering word callbacks (highlight dies). Loudness is the device volume.
- **Not measured on device:** the real gap and whether `speak()` honors the pitch wrapper. Rerun `Tools/PauseLab/README.md` after any change to these.

## Scene breaks and the background narration pass (2026-10-31)
- **Scene breaks match whole class names only** (`HTMLText.replaceSceneBreaks`). Calibre editions class every body paragraph `pagebreak`; a substring match on "break" replaced whole chapters with rows of ⁂. A separator paragraph with no text becomes ⁂. A paragraph with text that carries a break class (Calibre's `break` = first paragraph of a new scene) keeps its text, with ⁂ drawn before it.
- **The background pass yields to the open book.** If the book being read is still queued, the pass flushes the book it is baking and switches immediately. The yielded book stays queued and skips its stored sentences on resume. Previously the open book waited until the other book finished.
- **Library badge:** only the book currently baking (`bakingBookID`) shows a spinner and a percentage, to one decimal. Other unfinished books show "Narration queued".

## Voice strategy (READ THIS FIRST — pivoted 2026-07-11)
- **Kokoro/FluidAudio HD is RETIRED from the active path.** Its Core ML models emit NaN durations → uncatchable `Int32(NaN)` trap in FluidAudio 0.15.5 (line 74 of KokoroAneSynthesizer), reproduced on iPhone 17 Pro / iOS 27 across ALL compute presets (.default/.cpuOnly/.aneTailGpu). Confirmed distinct from FluidAudio #667. Not fixable from our side. Kokoro itself stays retired (its code and models are gone).
- **iOS 27 has NO public developer TTS API.** SpeechAnalyzer/SpeechTranscriber are speech-to-TEXT. The "new 3B model" is recognition/Siri, not synthesis. Third-party synthesis = `AVSpeechSynthesizer` only.
- **The plan: Apple premium neural voice + prosody.** Apple's enhanced/premium neural voices (Siri read-aloud quality) ARE usable by third-party apps via AVSpeechSynthesisVoice — but are NOT installed by default (100MB+, user downloads via Settings → Accessibility → Spoken Content → Voices). `AppleSpeechEngine.resolveVoice` already prefers premium>enhanced>default. The reader settings now show the live voice quality and prompt to download a neural voice when only a compact one is present (`AppleSpeechEngine.voiceInfo` / `hasNeuralVoiceInstalled`). Prosody enrichment (SSML, just-ahead/background) layers cadence on top — still opt-in, never blocks playback.

## HD Voice (experimental, opt-in, default OFF): Kyutai Pocket TTS
- **What:** an optional second engine, `PocketSpeechEngine` (`Cadence/Speech/HD/`), running Kyutai Pocket TTS (CC-BY-4.0) through the FluidAudio Core ML pipeline (Apache-2.0). fp16 weights, `.gpu` placement, `.avoidNeuralEngine` (the Neural Engine produced fp16 artifacts). Audio plays through `AVAudioEngine` (`AVAudioEngineHDOutput`); highlight follows frames actually played, so it stays correct at any rate.
- **Off switch:** Reading settings > "HD Voice (experimental)" (`hd.pocket.enabled`, default false). With it off, nothing in `Speech/HD/` runs and playback is the Apple path unchanged. Turning it on does nothing until the ~400 MB models are downloaded (`HDVoiceModelStore`, App Support/HDVoice, excluded from backup). "Delete downloaded voice" removes them.
- **Pin:** FluidAudio is pinned `exactVersion 0.18.0` in `project.yml` (same package family as the retired Kokoro engine). A bump is a deliberate, re-verified change.
- **Voices / licenses:** only `caro_davy` (female) and `peter_yearsley` (male), CC0 LibriVox. The shipped cosette/jean voices are CC BY-NC and are never downloaded (`HDVoiceSettings.allowedVoices`, `HDVoiceModelStore.shouldSkip`). Credits are shown in the settings section.
- **Word timing:** each synthesized sentence is run through `SpeechAnalyzer` (on-device speech recognition, ~3 s timeout) and `WordTimingAligner` maps recognized words onto the book's tokens. If under half the words match, or recognition is unavailable, it falls back to a proportional (syllable/punctuation weighted) estimate. Silence between sentences comes from `PauseShaper.Timing`.
- **Fallback (never silence):** any HD problem (load/synthesis error, timeout, NaN/empty/silent/over-long audio, route loss, interruption, stalled playback) calls `PocketSpeechEngine.onFailure` once. `ReadingSession.handleHDFailure` records `hd.pocket.lastFailure`, sets `hdFellBack`, frees the models and restarts `play()` on `AppleSpeechEngine` from `highlightedTokenIndex`. HD is not retried in that session until the user flips the switch off and on. Core ML ignores task cancellation, so native calls are raced against timeouts (`HDTimeout`).
- **Crash sentinel:** an `Int32(NaN)` trap (what killed Kokoro) cannot be caught. `HDVoiceSettings.beginAttempt/endAttempt` persist a depth counter around model load and synthesis; `CadenceApp.init` calls `recoverFromCrashIfNeeded()`. A non-zero depth at launch means the last run died inside a native HD call, so HD is switched off and the reason is shown in settings. Side effect: iOS killing the app in the background mid-synthesis also auto-disables HD at next launch.
- **Engine choice:** `ReadingSession.selectEngine()` runs at each `play()`: HD only if enabled && models installed && !fellBack, else Apple. Toggling or deleting mid-read restarts from the same word. The legacy `usesHDVoice`/`hdVoiceAvailable` properties are unused leftovers.
- **Unverified until on-device:** real-time factor, whether the NaN trap recurs, GPU use with the screen locked (expect fallback), Speech locale assets offline, highlight accuracy, actual download size.

## TTS engine selection + fallback (important)
- `ReadingSession.selectEngine()` picks the HD `PocketSpeechEngine` only when the HD setting is on && models are installed && HD has not failed this session; otherwise Apple `AVSpeechSynthesizer`. HD is OFF by default.
- HD cannot be judged in the simulator (GPU/Core ML behave differently); the real check is a physical device.
- Fallback: an HD failure fires `PocketSpeechEngine.onFailure` -> `ReadingSession.handleHDFailure` sets `hdFellBack` and restarts the read on the Apple engine. TTS is never silent even when HD can't run.
- Diagnostics: `Log` (OSLog, subsystem `com.heiloprojects.cadence`). Lifecycle events log at `.notice` (persisted); stream with `xcrun simctl spawn <dev> log stream --predicate 'subsystem == "com.heiloprojects.cadence"'`. `SpeechDiagnosticsTests` proves the Apple path (voice resolution + real word-boundary callbacks) works.

## Playback "preparing" feedback (why Play isn't instant)
- `ReadingSession.PlaybackPhase` (idle/preparingVoice/enriching(Double)/synthesizing/playing) is the observable state the `PlaybackBar` reads. Set through `play()`; cleared on pause/stop/finish/failure.
- The center control shows a **spinner** (preparingVoice/synthesizing) or a **determinate ring** (enriching), plus a caption ("Preparing HD voice…", "Preparing narration… NN%", "Generating audio…"). `playbackError` renders as an orange caption.
- Phase flips to `.playing` via `SpeechEngine.onDidBeginAudio` — fired by AppleSpeechEngine `didStart`/first word boundary, and by PocketSpeechEngine on the first scheduled buffer. This is the "audio actually out" signal (unit-tested: `appleEngineFiresDidBeginAudio`).
- `ProsodyEnricher.enrich(_:onProgress:)` reports 0→1 across paragraph groups; cache hit / passthrough report 1.0 instantly (no bar flash).
- `ReadingSession.prewarm()` runs on book open (`ReaderContainerView` `.task`) and is a no-op (the Apple engine has no model to warm); the HD engine loads its models on first Play.

## Device install (the "builds but doesn't show up" fix)
- Root cause was empty `DEVELOPMENT_TEAM` on the app target. Now set to `752QKBCTJR` in project.yml.
- Device build+install: `xcodebuild ... -destination 'id=<DEVICE_UDID>' -allowProvisioningUpdates build` then `xcrun devicectl device install app --device <UDID> <path>/Cadence.app`. Confirmed working on iPhone 17 Pro (iOS 27).
- A plain `xcodebuild ... build` for the SIMULATOR never installs to the phone — that was the confusion. Must target the device destination + devicectl install.

## Regenerating the project
`xcodegen generate` (resolves the pinned FluidAudio package). Info.plist is not managed by XcodeGen. Don't hand-edit the pbxproj.

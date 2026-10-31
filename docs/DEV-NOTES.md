# Cadence dev notes

Moved from CLAUDE.md (token audit 2026-10-11).

## Build
- `xcodegen generate` regenerates the project. **Do not** hand-edit `Cadence.xcodeproj`.
- Build: `xcodebuild -project Cadence.xcodeproj -scheme Cadence -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build`
- Test: same with `test` against a booted sim id. 109 tests currently green (2026-10-31).

## Architecture (key seams)
- `SpeechEngine` protocol → `AppleSpeechEngine` (default, word-boundary highlight via `willSpeakRangeOfSpeechString`) + `KokoroSpeechEngine` (HD neural, behind availability check). Reader talks only to the protocol.
- `ProsodyEnricher` → on-device Foundation Models call, gated by `ProsodyGuard` (pure, exhaustively tested). **Guardrail: the model may only insert allowed SSML markup; every word must be preserved or the enrichment is discarded and the original is spoken.** This is safety-critical — never weaken it without adding tests.
- `ReadingSession` owns position + presentation + autosave (throttled per spoken word, immediate on page turns/pauses).
- EPUB stack is dependency-free: `ZipArchive` (Compression framework) → `EPUBParser` → `XMLScan`/`HTMLText` → `Tokenizer`.
- Share-in ("Copy to Cadence" from Messages/Mail/Files) via `CFBundleDocumentTypes` + `LSSupportsOpeningDocumentsInPlace` in `Info.plist` (kept out of XcodeGen regen).

## Streaming prosody (the core feature — default ON)
- **Architecture:** speak now, enrich just-ahead. `AppleSpeechEngine` speaks the chapter as a QUEUE of per-sentence `AVSpeechUtterance`s. A background producer (`fillBuffer`) enriches sentences with SSML `lookAhead` (4) ahead of playback — like buffering a video stream. First sentence races a 1.5s enrichment deadline then speaks plain, so first-audio is ~1s.
- **Highlighting across SSML:** verified fact — `willSpeakRangeOfSpeechString` reports ranges against the utterance's STRIPPED text. Each utterance carries its sentence's `baseTokenIndex`; `globalToken(forNSRange:in:)` maps local range → global token. Word highlight survives SSML.
- **Enrichment:** `ProsodyEnricher.enrichSentence` — one Foundation Model call per sentence, `<speak>`-wrapped SSML, verified by `ProsodyGuard` (unchanged safety core). On failure/disable, speaks plain `<speak>`-wrapped text.
- **Persistence:** `ProsodyStore` (actor) caches verified SSML per book at `<App Support>/Cadence/Prosody/<bookID>-v<promptVersion>.json`, keyed by SHA256 of sentence text. A completed pass survives relaunch and never recomputes — the "buffer once, keep forever" half.
- **Default ON** when `enricher.isModelAvailable` (iOS 26+ Foundation Models). Sim/unsupported → passthrough, instant plain playback.
- **Kokoro/FluidAudio fully removed** — sources, bundled 82MB models, and the SPM dependency all deleted. App is much lighter. Apple `AVSpeechSynthesizer` (premium neural voice when installed) is the only engine.

## Model sessions and failure handling (2026-10-31)
- **Bug fixed:** `ProsodyBaker.shared` kept ONE `LanguageModelSession` forever. Its transcript grew with every call and overflowed the ~4096-token window after a few dozen sentences; from then on every `respond` threw. `bake()` treated that like a guard rejection and cached the plain sentence PERMANENTLY, so most of a long book was baked "plain" for good.
- **Fresh session per model call** (`ProsodyBaker.makeSession`, called once per attempt). Chosen over "recycle every N calls" because every prompt is self-contained, so history is worthless and bleeds one sentence's choices into the next, and because overflow becomes impossible rather than rare. The one-at-a-time `inFlight` gate stays: the model, not the session, is the shared resource, and concurrent `respond` traps. The seam is `ProsodyModelSession` (tests inject scripted sessions).
- **Generation error != guard rejection.** `bake()` caches "speaks plain" ONLY for: a `ProsodyGuard` rejection, a deterministic model decline (guardrail, refusal, unsupported language, context overflow on a fresh session; these arrive as `ProsodyModelError.declined`), and a target longer than `ProsodyBaker.maxTargetCharacters` (1200; the model is not called). Anything else (model unavailable, assets, rate limit, cancellation, unknown) returns `Baked.failed == true`: spoken plain this once, NOT stored, retried on a later pass. `ProsodyEnricher` does not pin failed results in its in-memory cache either.
- **Pass coordinator:** failed sentences do not count toward `progress` (a book with failures stays below 100% in the library) and the book is NOT marked done, so the next launch re-walks it (baked sentences skip via the store, failures retry). After `maxConsecutiveFailures` (10) in a row the pass stops for the launch (the model is down, not the sentences) and does not restart until relaunch.
- **No migration needed:** `ProsodyStore.promptVersion` is bumped (5, with the context-aware prompt below), which deletes every older cache file including the poisoned v4 ones, and the `prosodyBaked.v<N>` done-key changes with it, so every book is re-baked.
- **Device only:** the real error mapping (`SystemModelSession.classify`, `GenerationError` and iOS 27 `LanguageModelError`) cannot be exercised on the simulator, which has no model.

## Context-aware emphasis (2026-10-31)
- The model now sees the sentence before and after the target, and whether the target is narration, dialogue or mixed, so its one `<emphasis>` can fit the scene. `ProsodyBaker.prompt(target:context:)` is the ONE prompt builder: the target sits between `[TARGET START]` / `[TARGET END]`; the instructions say to mark only inside the target and return only the target.
- Context lines are advisory and sanitized (labels neutralized, control characters and newlines collapsed, truncated to `maxContextCharacters` keeping the end nearest the target). `ProsodyGuard` still validates the output against the TARGET alone, so context can never change the spoken words. Echoed target labels are dropped from the reply before the guard.
- `QuoteScanner` (curly and straight double quotes, quotes spanning sentences, state reset after a paragraph or scene boundary) decides dialogue vs narration. Single quotes are NOT handled (apostrophes would misfire), so single-quote dialogue is read as narration, the safe direction.
- `ProsodyContext.build([Sentence])` is the ONE builder, used by `AppleSpeechEngine.speak()` and `ProsodyPassCoordinator`. The engine chunks the WHOLE chapter for context even on a mid-chapter start (`ProsodyContext.contexts(for:within:)`); a partial first sentence takes the context of the sentence containing it. A scene break cuts context in both directions.
- The cache is keyed by sentence text alone, so the same sentence in a different context reuses its first cached result. Accepted: repeated short lines ("No.") would otherwise cost a model call each and the emphasis difference is minor.
- Known quirk (not fixed, outside scope): `SentenceChunker` starts its slice at the first WORD token, so the first sentence of a chunking loses leading punctuation. A chapter opening on a quote mark therefore scans as narration for that sentence and the quote then reads as a stray closer (ignored); it degrades to narration, never to wrong words.
- `Tools/PauseLab` builds contexts the same way and `build.sh` compiles `QuoteScanner.swift` and `ProsodyContext.swift`.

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

## Voice lookup by identifier, and the test-host guard (2026-10-31)
- **Voice lookup:** iOS 26.0/26.1 regressed `AVSpeechSynthesisVoice(language:)` (returns the default voice, not the best: https://developer.apple.com/forums/thread/804648). Every voice handed to an utterance is now fetched with `AVSpeechSynthesisVoice(identifier:)`: `SpeechTuning.voice(identifier:)` / `resolveVoice(identifier:gender:)` (a chosen voice, else the old premium > enhanced > default pick). The automatic pick itself re-fetches its winner by identifier. The language lookup survives only as the last resort when no English voice is installed. Revert = `git revert` of this commit; there is no setting, the automatic pick chooses the same voice as before.
- **Test host:** under `xcodebuild test` the app is the test host. It used to seed the DEBUG sample books and run the background prosody pass over them (FoundationModels failing in a loop on the simulator), so tests passed in ~5 s and `xcodebuild` then hung. `AppEnvironment.isRunningTests` (env var `XCTestConfigurationFilePath`) now turns off `ProsodyPassCoordinator` (`isAvailable` is false) and `SampleBookSeeder.seedIfNeeded`. Normal launches are unaffected.
- **`xcodebuild test` can still hang after all tests pass (NOT fixed, diagnosed 2026-10-31).** The guard above stops the background pass, but the hang persists, so that was not the whole cause. Evidence: it reproduces with only `SpeechDiagnosticsTests`; `VoiceResolutionTests` and `ProsodyBakerTests` alone exit cleanly. In the stuck host, the main thread idles in `RunTestsFromRunLoop` while a cooperative thread sits in Swift Testing's `startRuntimeIssueDetection` -> `HarnessEventHandler.handleRuntimeIssue` -> `XCTSourceCodeContext.prepareForReporting` -> CoreSymbolication (debug-map load, `CSFileIsCoreFile`) -> `open()`, which never returns (the `.o` files it is after open fine from a shell). The runtime issue being reported is Apple's `[AXCommon] Potential Structural Swift Concurrency Issue: unsafeForcedSync` logged when speech-voice APIs run off the main actor. Workaround: run xcodebuild in the background, wait for `Test run with N tests ... passed`, then kill only that run's xcodebuild and host PIDs.

## Voice strategy (READ THIS FIRST — pivoted 2026-07-11)
- **Kokoro/FluidAudio HD is RETIRED from the active path.** Its Core ML models emit NaN durations → uncatchable `Int32(NaN)` trap in FluidAudio 0.15.5 (line 74 of KokoroAneSynthesizer), reproduced on iPhone 17 Pro / iOS 27 across ALL compute presets (.default/.cpuOnly/.aneTailGpu). Confirmed distinct from FluidAudio #667. Not fixable from our side. `ReadingSession.engine` now always returns `appleEngine`; `hdVoiceAvailable` is false. Kokoro code + bundled models still in tree but dead — safe to delete later.
- **iOS 27 has NO public developer TTS API.** SpeechAnalyzer/SpeechTranscriber are speech-to-TEXT. The "new 3B model" is recognition/Siri, not synthesis. Third-party synthesis = `AVSpeechSynthesizer` only.
- **The plan: Apple premium neural voice + prosody.** Apple's enhanced/premium neural voices (Siri read-aloud quality) ARE usable by third-party apps via AVSpeechSynthesisVoice — but are NOT installed by default (100MB+, user downloads via Settings → Accessibility → Spoken Content → Voices). `AppleSpeechEngine.resolveVoice` already prefers premium>enhanced>default. The reader settings now show the live voice quality and prompt to download a neural voice when only a compact one is present (`AppleSpeechEngine.voiceInfo` / `hasNeuralVoiceInstalled`). Prosody enrichment (SSML, just-ahead/background) layers cadence on top — still opt-in, never blocks playback.

## (dead) Neural voice (Kokoro / FluidAudio) — PRE-BUNDLED, OFFLINE
- HD voice = **FluidAudio** SPM package (Apache-2.0, pinned `0.15.5`), driving Kokoro-82M as a 7-stage Core ML pipeline on the ANE. Wrapped by `KokoroSynthesizer` (actor) behind `KokoroSpeechEngine`.
- **Models ship IN the app binary** (`Resources/KokoroModels/`, ~82MB, opaque folder reference). `KokoroAssetInstaller.installIfNeeded()` runs at launch (before any TTS): copies the tree into `<App Support>/fluidaudio/Models/` and sets `ModelHub.offlineMode = true`. FluidAudio then loads locally and NEVER hits the network. No first-run download.
- Bundle layout mirrors FluidAudio cache paths exactly: `KokoroModels/ANE/` (7 `.mlmodelc` + `vocab.json` + voice `.bin`s) and `KokoroModels/kokoro/` (G2PEncoder/Decoder + g2p_vocab.json). Both required for English init.
- **Voices are converted from hexgrad/Kokoro-82M `.pt` packs** (`[510,1,256]` fp32 → `[510,256]` row-major `.bin`). Validated byte-identical to FluidInference's shipped `af_heart.bin` (same MD5) — conversion is provably correct. Bundled: `af_heart`, `af_bella` (female), `am_michael`, `am_adam` (male). Add more by converting their `.pt` the same way (~510KB each).
- Voice map: female → `af_heart`, male → `am_michael`. Speed passed straight through (0.5–2.0).
- Word highlight on the neural path is proportional-estimate (`synthesize` returns a finished WAV, not per-word timestamps). Fine for sentence chunks; revisit with `synthesizeDetailed` for tighter sync.
- First device run: ~15s model compile (Core ML, one time), then cached. No network needed ever.

## TTS engine selection + fallback (important)
- `ReadingSession` picks Kokoro-HD only when `usesHDVoice && kokoroEngine.isAvailable && !hdFellBack`; otherwise Apple `AVSpeechSynthesizer`. HD is OFF by default (`preferHDVoice` defaults false).
- **Simulator cannot run the Kokoro Core ML models** — they need the ANE/MPSGraph backend the sim lacks (`E5RT: Espresso exception "MpsGraph backend validation on incompatible OS"`). Models LOAD fine in-sim but `synthesize()` throws → returns nil. HD voice only truly works on a physical device.
- Fallback: if Kokoro yields no audio on chunk 0, `KokoroSpeechEngine.onFailure` fires → session sets `hdFellBack` and restarts the read on the Apple engine. So TTS is never silent even when HD can't run.
- Diagnostics: `Log` (OSLog, subsystem `com.heiloprojects.cadence`). Lifecycle events log at `.notice` (persisted); stream with `xcrun simctl spawn <dev> log stream --predicate 'subsystem == "com.heiloprojects.cadence"'`. `SpeechDiagnosticsTests` proves the Apple path (voice resolution + real word-boundary callbacks) works.

## Playback "preparing" feedback (why Play isn't instant)
- `ReadingSession.PlaybackPhase` (idle/preparingVoice/enriching(Double)/synthesizing/playing) is the observable state the `PlaybackBar` reads. Set through `play()`; cleared on pause/stop/finish/failure.
- The center control shows a **spinner** (preparingVoice/synthesizing) or a **determinate ring** (enriching), plus a caption ("Preparing HD voice…", "Preparing narration… NN%", "Generating audio…"). `playbackError` renders as an orange caption.
- Phase flips to `.playing` via `SpeechEngine.onDidBeginAudio` — fired by AppleSpeechEngine `didStart`/first word boundary, and by KokoroSpeechEngine on the first scheduled buffer. This is the "audio actually out" signal (unit-tested: `appleEngineFiresDidBeginAudio`).
- `ProsodyEnricher.enrich(_:onProgress:)` reports 0→1 across paragraph groups; cache hit / passthrough report 1.0 instantly (no bar flash).
- `ReadingSession.prewarm()` runs on book open (`ReaderContainerView` `.task`): warms the Kokoro model (if HD on) and primes the chapter's enrichment cache so Play usually feels instant. Heavy work stays off-main via the engine actor.

## Device install (the "builds but doesn't show up" fix)
- Root cause was empty `DEVELOPMENT_TEAM` on the app target. Now set to `752QKBCTJR` in project.yml.
- Device build+install: `xcodebuild ... -destination 'id=<DEVICE_UDID>' -allowProvisioningUpdates build` then `xcrun devicectl device install app --device <UDID> <path>/Cadence.app`. Confirmed working on iPhone 17 Pro (iOS 27).
- A plain `xcodebuild ... build` for the SIMULATOR never installs to the phone — that was the confusion. Must target the device destination + devicectl install.

## Regenerating the project
`xcodegen generate` — the `KokoroModels` folder is a `type: folder` resource (opaque) and is excluded from the `Cadence` source glob so `.mlmodelc` bundles aren't exploded. Info.plist is not managed by XcodeGen. Don't hand-edit the pbxproj.

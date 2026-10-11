# Cadence dev notes

Moved from CLAUDE.md (token audit 2026-10-11).

## Build
- `xcodegen generate` regenerates the project. **Do not** hand-edit `Cadence.xcodeproj`.
- Build: `xcodebuild -project Cadence.xcodeproj -scheme Cadence -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' build`
- Test: same with `test` against a booted sim id. 24 tests currently green.

## Architecture (key seams)
- `SpeechEngine` protocol → `AppleSpeechEngine` (default, word-boundary highlight via `willSpeakRangeOfSpeechString`) + `KokoroSpeechEngine` (HD neural, behind availability check). Reader talks only to the protocol.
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
- **Kokoro/FluidAudio fully removed** — sources, bundled 82MB models, and the SPM dependency all deleted. App is much lighter. Apple `AVSpeechSynthesizer` (premium neural voice when installed) is the only engine.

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

# Cadence pause-fix: handoff (torres, 2026-10-31, stopped at compaction cap)

NOTHING COMMITTED (brief forbids it). Scratchpad SP=/private/tmp/claude-501/-Users-ryan-Documents-Development/1426705a-707c-4af6-9dd8-ac2954932a97/scratchpad

## State of the repo (uncommitted, on top of Jul 16 WIP)
DONE, behavior-preserving:
- Cadence/Speech/SpeechTuning.swift (NEW): one home for utterance voicing (Params, makeUtterance, resolveVoice, mapRate). AppleSpeechEngine.enqueue uses it; AppleSpeechEngine.resolveVoice/mapRate are forwarders (SpeechDiagnosticsTests use them). `boundaryPause(_:)` is a PLACEHOLDER returning 0 -> replace with PauseShaper.Timing.
- Cadence/Speech/ProsodyBaker.swift: added `static func finalize(raw:original:) -> String?` (guard then ensureSpeakWrapped; ~L166), `generate(_:)` internal. Prompt (L24-56) still v3, ProsodyStore.promptVersion still 3 (ProsodyStore.swift:25).
- Tools/PauseLab/{corpus.txt, main.swift, build.sh, analyze.py}: working lab (see README steps below). No README.md yet.
WRITTEN, typechecks standalone (swiftc -typecheck OK), NOT wired, NOT tested:
- Cadence/Speech/PauseShaper.swift: `PauseShaper.shape(_ ssml) -> String` strips all model <break>, adds 330ms break after words ending ; or :, 420ms after ... / the ellipsis char, 160ms breath before a clause-opener conjunction in no-pause runs >= 14 words. `PauseShaper.Timing` holds all pause constants (afterSentence 0.45s, afterParagraph 0.80s, afterScene 1.20s are UNTUNED guesses).

## Next edits, in order
1. Hook shaping: in ProsodyBaker.finalize return `PauseShaper.shape(ensureSpeakWrapped(raw))`, and make ProsodyBaker.wrap return `PauseShaper.shape("<speak>\(xmlEscape(text))</speak>")`. Check ProsodyBakerTests (expects `<speak>` prefix/contents; cached-SSML test returns stored value verbatim) and SpeechDiagnosticsTests.wrapEscapesXML (&amp; and &lt;3 must survive; PauseShaper skips entities).
2. Bump ProsodyStore.promptVersion 3 -> 4; revise prompt L36-56: no <break> tags (pauses are automatic), keep emphasis only.
3. SentenceChunker.swift: add `pauseAfter` (.sentence/.paragraph/.scene, default .sentence) to Sentence, computed from the text between tokens[e].range.upperBound and tokens[e+1].range.lowerBound (contains HTMLText.sceneBreak "\u{2042}" -> scene; contains "\n\n" -> paragraph). Merge .bySentences fragments when previous ends with a title abbreviation (Mr Mrs Ms Dr St Mt Jr Sr Prof Capt Col Gen Lt Sgt Rev Hon vs Fr Gov Pres Sen Rep Mme Mlle) or next starts lowercase, only when no newline in the gap. Keep ReaderTextFidelityTests.sceneBreakProducesNoSpokenSentence green (2 sentences, no dinkus).
4. SpeechTuning.makeUtterance takes the boundary; postUtteranceDelay = params.post + PauseShaper.Timing delay; AppleSpeechEngine.fillBuffer passes sentence.pauseAfter in BOTH enqueue calls (pronunciation path + enriched path). Delete boundaryPause placeholder.
5. Harness: main.swift use Sentence.pauseAfter + utterance.postUtteranceDelay instead of boundaryPause(kind); drop its local `SceneMarker` duplicate of HTMLText.sceneBreak; add PauseShaper.swift to Tools/PauseLab/build.sh source list.
6. analyze.py: classify inner-dash callback text ("gate--and") as `dash`, not misplaced.
7. Soft-voice sweep in the lab: pitch {1.03,0.97,0.92} x volume {1.0,0.9,0.8} x rate {1.0,0.95,0.9}; pick modest values; set in SpeechTuning.Params.standard. Measure LUFS, centroid, f0, words/min.
8. Tests: PauseShaperTests (breaks stripped; ;/:/... breaks; entities and "3:30" untouched; breath insertion; ProsodyGuard.isValidAnnotation true on output; idempotent), chunker merge + pauseAfter tests, SpeechTuning params/delay test. Keep ProsodyGuardTests intact.
9. `xcodegen generate`, then ONE `xcodebuild test` on ONE sim (iPhone 17 Pro A0E758C1-FE0B-45E0-8261-94C59EC35C7D; none booted now), default worker count.
10. Device: xcodebuild -project Cadence.xcodeproj -scheme Cadence -configuration Debug -destination 'id=00008150-001A3C183641401C' -derivedDataPath $SP/cadence-dd -allowProvisioningUpdates build; then xcrun devicectl device install app --device 00008150-001A3C183641401C $SP/cadence-dd/Build/Products/Debug-iphoneos/Cadence.app
11. docs/DEV-NOTES.md in product terms (pause rules, harness rerun); Tools/PauseLab/README.md; before/after m4a via ffmpeg into $SP.

## Rerun the lab
Tools/PauseLab/build.sh $SP/lab/pauselab
$SP/lab/pauselab --corpus Tools/PauseLab/corpus.txt --out $SP/lab/out --label NAME --mode plain|replay [--raw $SP/lab/out/raw-literal.json]
$SP/venv/bin/python -I Tools/PauseLab/analyze.py $SP/lab/out/NAME.json --whisper-model $SP/models/ggml-base.en.bin

## Baselines (Samantha compact, rate 1.0, pitch 1.03, vol 1.0, 48 utterances, gap-ms 0)
plain: mean pause err 186.6ms, misplaced 3, double 0, runons 1, LUFS -16.5, centroid 1988Hz, f0 174Hz. comma median 210ms (95% in 150-250), semicolon 210, period 0 (!), paragraph 0 (!), scene ~105.
literal-v3 (SYNTHETIC model stand-in, APPROXIMATED): err 172.1ms, misplaced 1, runons 4, comma 165ms (55% in range), period 0 (p90 549), paragraph 0, scene 254.
Real FM on this Mac returned ZERO breaks (47/48 answered). Real inter-utterance gap on device is UNMEASURED (harness models it with --gap-ms).

## Confirmed silence sources
- ProsodyBaker.swift:36-56 prompt asks for breaks at commas/semicolons/periods (explicit break REPLACES the engine's ~210ms natural pause; sentence-final break stacks on the inter-utterance gap).
- ProsodyGuard.swift:16 allowedTags permits any <break>; only words checked, so count/position/duration unchecked.
- SentenceChunker.swift .bySentences splits said-tags ("Where?" | she asked.) and mid-sentence after Mr./Dr./St. -> spurious sentence-end pauses.
- Paragraph and scene breaks produce NO pause: chunker drops the dinkus (HTMLText.swift:11 inserts it), "\n\n" is just trailing whitespace. Measured paragraph 0ms.
- AppleSpeechEngine.enqueue (via SpeechTuning) sets postUtteranceDelay 0 / pre 0: sentence-end pause rests entirely on the unmeasured queue gap.

## DONE 2026-10-31
All items complete; 109 tests green on sim; Release build installed to device. See final report. Nothing committed.

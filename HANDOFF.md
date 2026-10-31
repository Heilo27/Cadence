# HANDOFF (O'Brien, 2026-10-31)

Branch worktree-agent-ab6350f551d95cd6a. Do not push. Dialogue voice is OFF by default.

DONE (committed): Task 0 (d2497fa), Task 1 (context-aware emphasis, QuoteScanner, ProsodyContext, prompt builder; 39 targeted tests pass: ProsodyBakerTests + ProsodyContextTests).

NOT DONE: Task 2, full-suite run, Release build, DEV-NOTES line 8 test count (still 109).

Task 2 plan (nothing written yet):
1. Cadence/Speech/DialogueSplitter.swift on QuoteScanner: pieces from segments; pure sentences stay one piece; wordless segments merge into a neighbour; per-piece token count = Tokenizer.tokenize(piece).count; if sum != sentence.tokenCount fall back to unsplit; do not split a partial first sentence.
2. AppleSpeechEngine: UtteranceContext.endsSentence (default true); spokenCount increments only when endsSentence; `dialogueVoice` property (no SpeechEngine protocol change); pass voice: to SpeechTuning.makeUtterance; make globalToken(forNSRange:in:) internal (currently private static near the end of the file).
3. ReaderSettings: default-off toggle + voice identifier (r.* keys). ReaderSettingsSheet picker in Audio section. Minimal pass-through in ReadingSession.
4. EPUBDocument.language from dc:language (EPUBParser.swift ~line 41-47, construction ~line 72).
5. SpeechTuning.orderVoices: book language first, then premium, enhanced.
6. Tests incl. word callbacks map to right tokens for split utterances. DEV-NOTES section (default OFF, how to revert). Commit.

Verify: ONE `xcodebuild test` on UDID 0A0D22D8-804E-45D5-901A-5952C57C81D7 with -derivedDataPath build/DD, background to a log, wait <=270 s; on "Test run with N tests" kill -9 only your own xcodebuild and test-host PIDs. Then update DEV-NOTES line 8 with N. Then `xcodebuild build -scheme Cadence -configuration Release -destination generic/platform=iOS`. Also run Tools/PauseLab/build.sh.

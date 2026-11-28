# Task Board — Epic on feature/natural-voice

**Epic:** Epic on feature/natural-voice
**Last Updated:** 2026-11-28

---

## Legend

- 🔴 **Blocked** — Cannot proceed until blocker resolved
- 🟡 **In Progress** — Actively being worked
- 🔵 **Ready for Review** — Work complete, needs agent sign-off
- 🟢 **Ready** — Approved, ready for next phase
- ✅ **Done** — Complete and merged

---

## 🔴 Blocked

| ID | Title | Assignee | Blocker | Since |
|----|-------|----------|---------|-------|
| TASK-026 | Reader page jumps back and forth while narration follows the highlight; text draws over itself at the top | torres | Oscillation does not reproduce on the simulator (Debug, Apple TTS, both scroll implementations, 3 runs each); needs a Debug device capture with HD voice using branch diag/reader-oscillation-trace | 2026-11-12 |

---

## 🟡 In Progress

| ID | Title | Assignee | Started | Notes |
|----|-------|----------|---------|-------|
| | | | | |

---

## 🔵 Ready for Review

| ID | Title | Completed By | Reviewer | Submitted |
|----|-------|--------------|----------|-----------|
| TASK-014 | Lock-screen narration stops after ~20–30 s on the Apple voice (background audio leans on the prosody pass) | scotty | — | 2026-11-11 |
| TASK-015 | Reader chrome: top/bottom bars fade away on their own and return only on a tap (never on scroll) | obrien | — | 2026-11-11 |
| TASK-017 | Make HD voice (Pocket TTS) the default engine; fetch the model automatically, Apple until it's ready | scotty | — | 2026-11-11 |
| TASK-020 | DEBUG voice badge stays over the text when the bars are hidden | obrien | — | 2026-11-11 |
| TASK-029 | Next chapter button does not register a hit (reported on-device, build a7fd643) | torres | — | 2026-11-12 |

---

## 🟢 Ready

| ID | Title | Approved By | Ready Since |
|----|-------|-------------|-------------|
| TASK-018 | Flaky: HDReadingSessionTests.hdFailureFallsBackToAppleRecordsReasonAndDoesNotRetryUntilToggled under full-suite load | — | 2026-11-11 |
| TASK-021 | Library settings HD Voice section lacks download status | — | 2026-11-11 |
| TASK-022 | UI-test launches must not start the HD auto-download | — | 2026-11-11 |
| TASK-023 | ReaderChromeUITests: tap-reveal fails ("tap on hidden bars did not reveal them") — root-cause | — | 2026-11-11 |
| TASK-024 | Reader position: pin or justify the two unpinned guards + fix U4/U8 UI-test races (from TASK-019 QA) | — | 2026-11-11 |
| TASK-028 | Tests: HD auto-downloader starts a real 313 MB model download inside the test host and pollutes the sim's HDVoice folder | — | 2026-11-12 |
| TASK-030 | QABadgeUITests uses stale isHittable as bar-state oracle | — | 2026-11-12 |
| TASK-032 | Whole-app efficiency audit: CPU, GPU/ANE and battery | — | 2026-11-13 |
| TASK-033 | Efficiency: ProsodyStore.flush rewrites the whole map on every flush | — | 2026-11-12 |
| TASK-034 | Efficiency: HD aligner builds a CAF file and a SpeechAnalyzer for every sentence | — | 2026-11-12 |
| TASK-035 | Efficiency: HD compute-placement swap reloads the models | — | 2026-11-12 |
| TASK-036 | Efficiency: HD models stay resident in memory while narration is paused | — | 2026-11-12 |
| TASK-037 | Efficiency: saveProgress and noteSilentScroll write cadence | — | 2026-11-12 |
| TASK-038 | Efficiency: measure the NarrationKeepAlive silent engine's cost | — | 2026-11-12 |
| TASK-042 | HD voice occasionally repeats a word | — | 2026-11-13 |
| TASK-043 | Speech hardening: live lexicon updates + snap in defaultSpeechRate setter | — | 2026-11-13 |
| TASK-044 | Merge pending perf branches (perf/efficiency 8ce8718, perf/efficiency-reader 8842877) | — | 2026-11-14 |
| TASK-045 | HD word alignment: stop running a full SpeechAnalyzer per sentence via temp files | — | 2026-11-14 |
| TASK-046 | Narration hot-path quick wins: scroll, saves, time-pitch bypass, prosody flush, main-actor parse | — | 2026-11-14 |
| TASK-047 | Stability: zip inflate size cap, HD underrun re-anchor while paused, releaseModels/shutdown race | — | 2026-11-14 |
| TASK-048 | Test suite hygiene: real-book tests depend on Playwrite files outside the repo and exceed the 60 s limit; reconcile test count | — | 2026-11-14 |
| TASK-049 | Headphone button pauses reading but never resumes it | — | 2026-11-28 |

---

## ✅ Done

| ID | Title | Completed | Final Sign-off |
|----|-------|-----------|----------------|
| TASK-001 | Background narration pass for all saved books while app is alive | 2026-10-31 | — |
| TASK-002 | Abbreviation periods treated as sentence ends (Mr./Mrs./initials pause mid-sentence) | 2026-11-01 | — |
| TASK-003 | Word highlight skips to words not being spoken (about one sentence off) | 2026-11-01 | — |
| TASK-004 | Speed control ineffective: 2.0x barely differs from 1.2x | 2026-11-01 | — |
| TASK-005 | Text-to-speech edge cases left open after TASK-002/003 (quotes, abbreviations, paragraph alignment) | 2026-11-01 | — |
| TASK-006 | Audio interruptions, route changes and lock-screen commands misbehave | 2026-11-01 | — |
| TASK-007 | EPUB text extraction leaks CSS/title, drops chapters, mangles entities | 2026-11-01 | — |
| TASK-008 | Library/import/settings/persistence defects (launch crash, silent import errors, ignored defaults) | 2026-11-01 | — |
| TASK-009 | Polish: speech/audio/library conditions from TASK-005, 006, 008 | 2026-11-01 | — |
| TASK-010 | Polish: EPUB extraction conditions QA-1..7 from TASK-007 | 2026-11-01 | — |
| TASK-011 | Highlight drift: SentenceChunker/SSMLOffsetMap re-tokenize fragments, token counts drift from chapter.words | 2026-11-01 | — |
| TASK-012 | Speak honorifics as words (Mr. pause on device), Messrs split, suffix-aware lexicon | 2026-11-03 | — |
| TASK-013 | Prosody pass: stop re-walking finished books every launch; add a user "stop preparing" switch | 2026-11-11 | — |
| TASK-019 | Reading by sight doesn't save position: reopening lands at chapter start | 2026-11-12 | — |
| TASK-025 | HD voice drops to Apple (Karen) mid-session and stays there until HD is toggled off/on | 2026-11-12 | — |
| TASK-027 | Moving the reading/playback position takes a tap-and-hold on text; a plain tap only shows or hides the bars | 2026-11-12 | — |
| TASK-031 | Triage unit-test failures on merge/reader-027 (TASK-019+027 into main) | 2026-11-12 | — |
| TASK-039 | HD voice: resume after an interruption with no 'ended' notification plays nothing, stalls, falls back | 2026-11-13 | — |
| TASK-040 | HD voice ignores pronunciation corrections | 2026-11-13 | — |
| TASK-041 | Speed steps 0.7–1.5x in 0.1 increments, max 1.5x | 2026-11-13 | — |
| TASK-050 | Narration intermittently stutters or repeats words | 2026-11-28 | — |

---

## Quick Stats

| Status | Count |
|--------|-------|
| Blocked | 1 |
| In Progress | 0 |
| Ready for Review | 5 |
| Ready | 22 |
| Done | 21 |
| **Total** | **50** |

---

*Auto-generated by Ticketmaster*

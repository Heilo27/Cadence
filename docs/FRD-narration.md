# FRD: Narration

What the listener experiences. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: DEV-NOTES, TASK-002 to TASK-009.

## NAR-1 Sentence boundaries
Narration pauses between sentences, not inside them. One rule decides this for the pause between sentences, the breaths inside them and the word highlight timing, so they never disagree.
- AC1: Honorifics and abbreviations (Mr., Mrs., Dr., St., Messrs., Mmes., Drs., e.g., i.e.) never get a sentence pause. "Mr. Smith left." is one sentence.
- AC2: A period before a number does not end a sentence ("Oct. 4", "ca. 1850", "Fig. 3", "She counted them. 4 men were there.").
- AC3: Exception: lowercase "no." before a number ends the sentence ("He said no. 4 men left."). Accepted trade-off: "house no. 4" is cut as well.
- AC4: "Jr.", "Sr.", "etc.", "a.m." and "p.m." end the sentence before a capital ("John Smith Jr. He left.") and continue before a lowercase word.
- AC5: A quote that opens right after an em dash belongs to the sentence it opens.
- AC6: A blank line or scene break always ends a sentence.

## NAR-2 Word highlight
- AC1: The highlighted word is the word being spoken, on both voices, around quotes, entities and emphasis.
- AC2: The highlight and the sentence pause agree on where a sentence ends (NAR-1), so the highlight does not drift across an abbreviation.
- AC3: With the HD voice, timing comes from the audio; if that is unavailable it is estimated from word length and punctuation.
- AC4: The highlight never drifts from the text over a whole chapter. Every word the app counts, on either voice, is a word of the chapter's own word list; no sentence, dialogue piece, pronunciation respelling or speech markup is counted by splitting it into words on its own. Short strings split into words differently alone than inside a chapter ("I'm sorry?", "R.A.B.?"), so this is what keeps the highlight on the spoken word after such text. The highlight follows the spoken word even when the narration pass adjusts punctuation or letter case in the speech text (a dropped comma, a changed quotation mark, "yes" for "Yes"): each spoken word is matched, letter for letter and digit for digit, to the chapter word it came from. Speech text whose letters or digits genuinely differ from the chapter's words cannot be matched, so no word is highlighted for it; that is a defect, never something the app quietly re-splits into words itself.
- AC5: Resuming from the middle of a chapter (a saved position) starts the highlight on the saved word, with the same word counts as reading from the start.

## NAR-3 Speed
- AC1: Every speed step from 0.5x to 3x is audibly different from its neighbours, on both voices.
- AC2: Changing speed while reading takes effect at once, from the current word.

## NAR-4 Interruptions
- AC1: A call, Siri or an alarm pauses narration. When the system allows, it resumes at the same word.
- AC2: Losing headphones or a Bluetooth speaker pauses narration, and it stays paused.
- AC3: An interruption never switches the HD voice to the Apple voice.
- AC4: If the HD voice cannot restart, it retries for about 5 seconds, then falls back to the Apple voice. Narration is never left silent.

## NAR-5 Lock screen
- AC1: Play and Pause work from the lock screen and from AirPods. Play resumes a paused read where it stopped.
- AC2: At the end of the book the lock screen controls clear.
- AC3: Narration keeps going with the screen locked or the app in the background, for as long as the book plays, on both voices. It does not depend on the narration pass (the prosody bake, its background tasks, or the "prepare narration" setting): with the pass off, idle or finished, the voice speaks on. The system voice renders its speech outside the app, so while it speaks the app holds its own silent audio output open to stay classed as an audio app.
- AC4: Pausing (lock screen, AirPods, in the reader) releases that output, so the app can suspend as usual; Play takes it again. It is also released at the end of the book and when narration is stopped. Moving to another chapter while playing does not drop it.
- AC5: Diagnosis aid: the app keeps a small narration trace (event names and counters, no book text) in Application Support, `narration-trace.log`, capped at 64 KB. It records background/foreground changes, queue state, pause/resume/stop and when the keep-alive starts and stops, so a lock-screen stop can be read off the device.

## NAR-6 Spoken forms
How a written word is said, without changing what is shown. The word on screen stays as written, and the highlight stays on it.
- AC1: Honorifics are spoken as the words they stand for, on both voices, from one list: Mr. is "Mister", Mrs. "Missus", Ms. "Miz", Dr. "Doctor", Prof. "Professor", Messrs. "Messieurs". The period after an honorific is not spoken as a stop ("Mr. Weasley" has no pause after "Mister"); a sentence that ends on one ("He called Dr.") keeps its period. Lowercase "mr" and "dr" are left alone. Drs. is "Doctors" and Mmes. "Mesdames".
- AC1a: Capitals. An ALL-CAPS honorific is read as one when a period follows it ("MR. SMITH", "DR. SMITH"), and MR, MRS and MESSRS are read as honorifics even without a period ("MR SMITH"). MS and DR without a period stay as written (an initialism, a file type), and so do DRS and MMES.
- AC1b: Accepted limits. "Dr." is always read "Doctor", including a street ("Elm Dr.", "Drive"), and "Ms." is always read "Miz", including a unit. A Pronunciations entry can override the reading but it is not a fix: an entry for "Dr" replaces the spoken form of every "Dr" in every book (so "Dr. Smith" would be read with it too), and it keeps the period, which the voice may read as a pause. The lexicon has no per-sentence or per-book scope.
- AC2: Honorifics keep the sentence's natural pacing: a sentence with an honorific is spoken with the same emphasis and pauses as one without. The highlight stays on the written word (no drift over a whole chapter).
- AC3: A pronunciation entry for a word also covers its plural and possessive forms: an entry for "Weasley" covers "Weasleys", "Weasley's", "Weasley’s" and "Weasleys'", with the ending spoken as written. Otherwise whole words only: "Sam" does not change "Samuel", and "Weasleyish" is left alone.
- AC4: A pronunciation entry no longer drops a sentence's natural pacing. The sentence keeps its emphasis and pauses, and the respelling is spoken in place of the written word. A respelling of several words is highlighted as the one written word.

## NAR-7 Default voice
Which voice reads, and how the better one arrives.
- AC1: The HD voice is the default. A new install, and an install where the voice switch was never touched, reads with the HD voice. A user who turned it off keeps it off. If the app ever switched HD off itself after a crash, it stays off until the user turns it on.
- AC2: With HD on and the voice not yet on the device, the app downloads it by itself, on Wi-Fi only unless the user allows cellular in reader settings. The download resumes after an interruption and shows its progress in reader settings. On cellular or offline it waits and says so, and starts when Wi-Fi returns. A download that is already running follows the same rule: if the phone drops from Wi-Fi to cellular (cellular not allowed) or goes offline, the download pauses and keeps what it has, and it carries on when Wi-Fi returns. A download the user started with the Download button runs on any connection.
- AC3: Until the voice is installed, the Apple voice reads. When it is installed, the HD voice takes over at the next sentence or chapter start, never in the middle of a sentence, and narration does not stop to switch.
- AC4: A user who cancels the download or deletes the voice is not downloaded to again until they turn HD on again.
- AC5: If the HD voice cannot continue for any reason, including a stall of about 8 seconds, the Apple voice carries on from the word being read. Narration is never left silent. The 8 seconds counts continuous silence while the voice is behind: audio that keeps running out and trickling in does not restart the count.
- AC6: With the screen locked or the app in the background, HD narration keeps going. The phone does not allow graphics-processor work from a background app, so the HD voice computes on the processor instead while the app is in the background, and returns to the graphics processor on return. If that cannot keep up, AC5 applies.
- AC7: There is one HD Voice switch. The switch in reader settings and the "HD Voice" switch in Library Settings are the same setting: either one changes it for every book, and it starts out on. There is no separate per-book or "new books" HD choice, and an older "Prefer HD voice" value saved by an earlier version is ignored. Turning it off also stops a running download; turning it on starts one if the voice is missing.
- AC8: The app turns HD off by itself only after a real crash. When the app quits while HD is working in the background, the likely cause is the phone ending a background app, so HD stays on; if that happens twice in a row with no successful background narration between, HD is turned off and the reason is shown. A quit while the app was open turns HD off at once. Accepted tradeoff: a crash that only happens in the background gets one extra attempt before HD is turned off, and a rare phone-ended quit while the app is open also turns HD off (the user can turn it back on).

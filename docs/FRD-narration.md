# FRD: Narration

What the listener experiences. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: DEV-NOTES, TASK-002 to TASK-009, TASK-013.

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

## NAR-7 Preparing narration
The enrichment pass reads a book ahead of time so narration sounds natural. It prepares each sentence once, and a finished book costs nothing on later launches.
- AC1: Retry cap. A sentence the on-device model fails to prepare is retried on later passes. After 3 failed passes, counted per book and kept across launches, it is stored as plain speech and counts as prepared, so one stubborn sentence can no longer keep a book unfinished. A failure inside the cap changes nothing: the sentence is retried and keeps its real enrichment if it succeeds. A pass counts a sentence only when its attempt failed, and counts it once per pass however many times it appears in the book. A pass that is interrupted (preparation switched off, the app suspended, the reader opens another book, the book deleted) counts nothing.
- AC1a: A run of 10 failures in a row still stops the pass (the model is down or throttled), but those failed attempts are counted first, so a book the model keeps refusing, including one throttled in the background, still finishes. Accepted trade-off: a long outage or background throttling can store the sentences it hit as plain speech, about 10 sentences per 3 passes. Plain speech is the same voice without the added emphasis.
- AC2: Done is remembered. A book with no sentence left to prepare is marked done for the current enrichment version and is not opened, parsed or sent to the model on later launches. A book whose file cannot be opened is remembered per file (size, modification time and app build) and is not opened again until the file or the app build changes.
- AC3: A "Prepare narration" switch in Settings, on by default, remembered across launches. Off: the pass stops at the next sentence boundary, the overnight and "Finish preparing narration" background tasks are cancelled and not scheduled, the app asks the system for no background time for it, and no new model call is made for any book. The queue is kept, so switching on again resumes from the saved sentences without redoing any.
- AC4: With the switch off narration still plays. A sentence with saved enrichment is spoken enriched, any other is spoken as plain Apple speech, and the reader's look-ahead does not call the model. Nothing is saved as plain while off, so switching on enriches those sentences later.
- AC5: The pass rests while the device is hot (thermal state serious or critical) and carries on by itself when it cools to fair or below. It makes no new model call while resting.
- AC6: Preparing a book does not make the library work harder. While one book is prepared, the library redraws only that book's cover (its percentage), never the other covers, and the app checks whether the on-device model is available once and again each time it returns to the foreground, never each time a cover is drawn. When the model becomes available (a model download finished, Apple Intelligence switched on), the library joins the queue on the next return to the foreground. Reason: a background run that redrew every cover on every prepared sentence, each time asking the model, hit the system's CPU limit twice in a day on a phone and was killed.
- AC7: The library says "Narration queued" or shows a percentage only for a book that is waiting for, or in, the pass. A finished book, a book whose file cannot be opened, and a book the pass has given up on for this launch (it failed to prepare and left the queue) show no label at all, on every launch. Reason: after a relaunch finished books read "Narration queued" although nothing would be done to them.
- AC8: Deleting a book removes everything the pass keeps about it: its saved sentences, its done mark, its "could not open" note and its library label.

## NAR-8 Default voice
Which voice reads, and how the better one arrives.
- AC1: The HD voice is the default. A new install, and an install where the voice switch was never touched, reads with the HD voice. A user who turned it off keeps it off. If the app ever switched HD off itself after a crash, it stays off until the user turns it on.
- AC2: With HD on and the voice not yet on the device, the app downloads it by itself, on Wi-Fi only unless the user allows cellular in reader settings. The download resumes after an interruption and shows its progress in reader settings. On cellular or offline it waits and says so, and starts when Wi-Fi returns. A download that is already running follows the same rule: if the phone drops from Wi-Fi to cellular (cellular not allowed) or goes offline, the download pauses and keeps what it has, and it carries on when Wi-Fi returns. A download the user started with the Download button runs on any connection.
- AC3: Until the voice is installed, the Apple voice reads. When it is installed, the HD voice takes over at the next sentence or chapter start, never in the middle of a sentence, and narration does not stop to switch.
- AC4: A user who cancels the download or deletes the voice is not downloaded to again until they turn HD on again.
- AC5: If the HD voice cannot continue for any reason, including a stall of about 8 seconds, the Apple voice carries on from the word being read. Narration is never left silent. The 8 seconds counts continuous silence while the voice is behind: audio that keeps running out and trickling in does not restart the count.
- AC6: With the screen locked or the app in the background, HD narration keeps going. The phone does not allow graphics-processor work from a background app, so the HD voice computes on the processor instead while the app is in the background, and returns to the graphics processor on return. If that cannot keep up, AC5 applies.
- AC7: There is one HD Voice switch. The switch in reader settings and the "HD Voice" switch in Library Settings are the same setting: either one changes it for every book, and it starts out on. There is no separate per-book or "new books" HD choice, and an older "Prefer HD voice" value saved by an earlier version is ignored. Turning it off also stops a running download; turning it on starts one if the voice is missing.
- AC8: The app turns HD off by itself only after a real crash. When the app quits while HD is working in the background, the likely cause is the phone ending a background app, so HD stays on; if that happens twice in a row with no successful background narration between, HD is turned off and the reason is shown. A quit while the app was open turns HD off at once. Accepted tradeoff: a crash that only happens in the background gets one extra attempt before HD is turned off, and a rare phone-ended quit while the app is open also turns HD off (the user can turn it back on).
- AC9: A failure of the HD voice is not permanent by itself. After the Apple voice takes over (AC5), the HD voice comes back by itself at the next sentence start, with no need to switch the setting off and on. It stays on the Apple voice, until the user switches HD off and on, when (a) the HD voice failed before it had produced any sound, since trying again would fail the same way, or (b) it has failed 3 times within 5 minutes, since a voice that keeps failing would make the reader switch voices over and over. The user's HD Voice switch is never changed by a failure.

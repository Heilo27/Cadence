# FRD: Narration

What the listener experiences. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: DEV-NOTES, TASK-002 to TASK-009.

## NAR-1 Sentence boundaries
Narration pauses between sentences, not inside them. One rule decides this for the pause between sentences, the breaths inside them and the word highlight timing, so they never disagree.
- AC1: Honorifics and abbreviations (Mr., Mrs., Dr., St., e.g., i.e.) never get a sentence pause. "Mr. Smith left." is one sentence.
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

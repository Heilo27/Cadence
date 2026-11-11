# Cadence truths (DRAFT for Ryan)

Status: DRAFT, written by O'Brien on 2026-11-10 from the code, CLAUDE.md and DEV-NOTES. Nothing here is Ryan-approved. Only Ryan amends a truth. New scope is tested against this file (Rule 8) until he edits it.

## Truths
1. **Reading comes first, and narration never blocks it.** A book opens and reads with or without the model, the HD voice or a network.
2. **Every word on the page is spoken.** Enrichment only adds emphasis and pauses; ProsodyGuard rejects anything that drops or changes a word, and the original is spoken instead.
3. **Plain Apple speech is always the floor.** Any failure of the model, the HD voice or a background task degrades to plain Apple TTS. Silence and crashes are never an option.
4. **Work is done once and remembered.** A sentence, a book and a broken file are each prepared or judged one time; later launches reuse the answer instead of paying again in battery and heat.
5. **The listener is in control of the device's effort.** Preparation is switchable, rests when the device is hot and yields to what the listener is doing.
6. **On device, private.** Text is never sent off the device; the model and the voices run locally.

## Anti-truths (what Cadence is not)
- Not a service that needs an account, a server or a connection to read or listen.
- Not a feature that trades the listener's battery or device temperature for marginally better emphasis.
- Not an editor of the author's words: spoken forms change how a word is said, never what is shown.
- Not an app that keeps retrying forever: a failure has a limit, then the plain voice.

## Open questions for Ryan
- Is truth 6 right as worded (no network at all, including future sync)? It is inferred from the stack, not from a decision on record.
- HD voice default: CLAUDE.md says default OFF; the code default is ON (surfaced separately).

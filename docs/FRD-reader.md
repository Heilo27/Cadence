# FRD: Reader

What the reader sees and touches. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: TASK-015.

## RDR-1 Reader bars
The top bar and the playback bar get out of the way while reading and come back only when the reader asks. Scrolling never asks.
- AC1: The bars are up when a book first opens and fade away on their own after about 3 seconds with nothing happening. Using a bar (touching it or any of its controls) starts the 3 seconds again. They do not fade while the settings or chapters sheet is open, or while a dialog or menu from a bar (reading speed, voice) is open; closing it starts the 3 seconds again.
- AC2: Scrolling never shows or hides the bars. This covers a drag, a fling, the coasting after a fling, and the touch that stops a fling. A tap that lands during or within a third of a second after a scroll counts as part of the scroll: it does not show or hide the bars and it does not move playback. Catching a fling with a finger is part of the scroll only for that one touch: if the finger drags on, or lifts without a tap, a later deliberate tap is an ordinary tap.
- AC3: A tap on the page while the bars are hidden shows them. It does not move playback, even when it lands on text. A tap on the page while the bars are showing hides them; if it landed on text, playback also jumps to that paragraph, as it always has.
- AC4: The bars fade (opacity); they do not slide or resize the page. While hidden they take no touches.
- AC5: With VoiceOver running the bars never fade, so every control stays reachable. A tap on text then only moves playback; it never hides the bars.
- AC6: The status bar follows the bars.
- AC7: A playback error is shown in the playback bar, so when one appears (or a different one replaces it) the bars come up and stay up. They stay until the error clears or the reader dismisses it by tapping the page to hide the bars; after either, the 3 seconds start again. Dismissing does not clear the error: the next tap that shows the bars shows it again, and the bars fade after 3 seconds as usual.

# FRD: Reader

What the reader sees and touches. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: TASK-015.

## RDR-1 Reader bars
The top bar and the playback bar get out of the way while reading and come back only when the reader asks. Scrolling never asks.
- AC1: The bars are up when a book first opens and fade away on their own after about 3 seconds with nothing happening. Using a bar (touching it or any of its controls) starts the 3 seconds again. They do not fade while the settings or chapters sheet is open; closing the sheet starts the 3 seconds again.
- AC2: Scrolling never shows or hides the bars. This covers a drag, a fling, the coasting after a fling, and the touch that stops a fling. A tap that lands during or within a third of a second after a scroll counts as part of the scroll: it does not show or hide the bars and it does not move playback.
- AC3: A tap on the page while the bars are hidden shows them. It does not move playback, even when it lands on text. A tap on the page while the bars are showing hides them; if it landed on text, playback also jumps to that paragraph, as it always has.
- AC4: The bars fade (opacity); they do not slide or resize the page. While hidden they take no touches.
- AC5: With VoiceOver running the bars never fade, so every control stays reachable. A tap on text then only moves playback; it never hides the bars.
- AC6: The status bar follows the bars.
Accepted trade-off: a playback error is shown in the playback bar, so it is not visible while the bars are hidden.

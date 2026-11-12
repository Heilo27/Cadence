# FRD: Reader

What the reader sees and touches. Rules are in product terms; how they are built is in DEV-NOTES.md.
Sources: TASK-015, TASK-019, TASK-027.

## RDR-1 Reader bars
The top bar and the playback bar get out of the way while reading and come back only when the reader asks. Scrolling never asks.
- AC1: The bars are up when a book first opens and fade away on their own after about 3 seconds with nothing happening. Using a bar (touching it or any of its controls) starts the 3 seconds again. They do not fade while the settings or chapters sheet is open, or while a dialog or menu from a bar (reading speed, voice) is open; closing it starts the 3 seconds again.
- AC2: Scrolling never shows or hides the bars. This covers a drag, a fling, the coasting after a fling, and the touch that stops a fling. A tap that lands during or within a third of a second after a scroll counts as part of the scroll: it does not show or hide the bars and it does not move playback. Catching a fling with a finger is part of the scroll only for that one touch: if the finger drags on, or lifts without a tap, a later deliberate tap is an ordinary tap.
- AC3: A plain tap anywhere on the page, on text or off it, only shows the bars when they are hidden and hides them when they are showing. It never moves playback or the place. Moving where you are reading takes a touch-and-hold on text: holding on a paragraph moves playback and the place to the start of that paragraph, with the bars showing or hidden, while narrating or reading silently. The hold leaves the bars as they were. A hold that is really a scroll (the finger drags, or it is the finger that caught a coasting page) moves nothing, and scrolling and the hold never fight: a drag scrolls the page as usual.
- AC4: The bars fade (opacity); they do not slide or resize the page. While hidden they take no touches.
- AC5: With VoiceOver running the bars never fade, so every control stays reachable, and a tap on the page does nothing. Each paragraph has a "Read from here" action that does what the touch-and-hold does: moves playback and the place to the start of that paragraph.
- AC6: The status bar follows the bars.
- AC7: A playback error is shown in the playback bar, so when one appears (or a different one replaces it) the bars come up and stay up. They stay until the error clears or the reader dismisses it by tapping the page to hide the bars; after either, the 3 seconds start again. Dismissing does not clear the error: the next tap that shows the bars shows it again, and the bars fade after 3 seconds as usual.
- AC8: Debug builds show a small diagnostic badge under the top bar (the voice in use and the current word). It is shown and hidden with the bars, with the same fade, so it never sits over the text once the bars have gone, and while hidden it takes no touches. Release builds do not contain it. The voice it names is the one actually speaking: "HD (Pocket)" while the HD voice is, otherwise the Apple voice (name, quality, neural voices installed), followed by "· HD fell back" once HD has failed in this session.

## RDR-2 Reading position
The book remembers one place, and it is wherever the reader last was: the word being spoken, or the word at the top of the page when they read by sight. Whichever happened last wins.
- AC1: Reading by sight saves the place. After scrolling with narration stopped and letting the page rest for a moment, closing the book (or leaving the app, or it being killed) and opening it again shows the same word at the top of the page, within one line. The place is the word at the top, not the start of its paragraph.
- AC2: Play starts from that place. After scrolling, Play starts at the word now at the top of the page, even if narration had been paused somewhere else before the scroll. Holding on a paragraph still starts from that paragraph.
- AC3: The place is in its own chapter. A place in a later chapter reopens on that chapter, at that word; changing chapter opens the new chapter at its start.
- AC4: There is one stored place. Narration and reading by sight share it, so there is no separate "scroll position" that can disagree with where Play would start. While narration is playing, the spoken word owns the place and scrolling does not change it.
- AC5: A tap never changes the place: showing the bars, hiding them (on text or off it), or a paused narration waiting to resume, is left as it was. Only a touch-and-hold on a paragraph (or VoiceOver's "Read from here") moves the place, RDR-1 AC3.

# AlignerBench

Per-sentence cost of HD word alignment: the pre-fix implementation (`LegacyAligner.swift`: temp CAF write and re-read, availability queried every call, one analyzer per sentence) against the shipped `SpeechAnalyzerWordAligner` (in-memory buffer, readiness and format cached, one analyzer per sentence).

Make clips (24 kHz mono wav, the HD engine's sample rate):

    say -o /tmp/ab/s1.aiff "The old lighthouse keeper climbed the stairs slowly." && afconvert -f WAVE -d LEF32@24000 -c 1 /tmp/ab/s1.aiff /tmp/ab/s1.wav

Build and run (macOS, en-US speech assets installed):

    zsh Tools/AlignerBench/build.sh /tmp/alignerbench && /tmp/alignerbench 3 /tmp/ab/s1.wav /tmp/ab/s2.wav /tmp/ab/s3.wav

It does one warm-up pass, then alternates legacy and current for the given number of rounds. Output per variant: wall ms per sentence, in-process CPU ms per sentence, block writes, and for legacy the temp files created, analyzers built and availability queries. Then a per-clip comparison of recognized words and the largest timestamp difference; the process exits non-zero if the words differ.

Know before trusting a number:
- Recognition runs out of process (speech daemon), so wall time includes inference that this change does not touch; the in-process CPU and the file and query counters are the part the fix removes.
- Wall time is noisy on a loaded Mac; compare runs taken back to back, which the alternation does.
- A single persistent analyzer fed every sentence in sequence was tried and rejected: recognition quality collapses after the first sentence, and a `SpeechTranscriber` cannot be shared across analyzers (the second hangs).

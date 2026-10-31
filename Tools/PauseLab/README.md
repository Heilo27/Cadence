# PauseLab

Offline loop that renders `corpus.txt` through the app's real speech sources (chunker, PauseShaper,
SpeechTuning) to WAV + JSON, then measures pause error per punctuation class, misplaced/double pauses,
run-ons, loudness (LUFS), spectral centroid, f0 and word fidelity (whisper WER).

Rerun (needs a venv with numpy/soundfile, `ffmpeg`, `whisper-cli` and a ggml-base.en model):

    zsh Tools/PauseLab/build.sh /tmp/pauselab && /tmp/pauselab --corpus Tools/PauseLab/corpus.txt --out /tmp/lab --label run --mode plain && python -I Tools/PauseLab/analyze.py /tmp/lab/run.json --whisper-model <ggml-base.en.bin>

Options: `--rate`, `--pitch <SSML pitch e.g. -10%|none>`, `--gap-ms`, `--mode plain|fm|replay`.

Know before trusting a number:
- `AVSpeechSynthesizer.write` ignores utterance `rate`/`pitchMultiplier`/`volume` for SSML-built utterances; only SSML `<prosody>` changes the audio. Voice softness therefore lives in `SpeechTuning.Params.prosodyPitch`.
- The CLI ignores `postUtteranceDelay`; the harness inserts the delay silence itself (`delay + PauseShaper.Timing.delayOverhead`). Real device gap is unmeasured.
- Pause measurement pads each utterance boundary by 25 ms (20 ms analysis windows otherwise report back-to-back joins as 0 ms).
- WER uses whisper with `-mc 0 -nf`; without them whisper-base sometimes drops passages of identical audio.
- `mode fm` needs Foundation Models, which returned zero breaks on this Mac; FM-path numbers are approximations.

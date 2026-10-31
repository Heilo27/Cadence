#!/usr/bin/env python3
"""PauseLab analyzer: measures pauses, loudness and word fidelity of a rendered run.

Usage (isolated mode, venv with numpy+soundfile):
    python -I Tools/PauseLab/analyze.py <run.json> [--whisper-model PATH] [--no-wer]
Writes <run>.metrics.json next to the run and prints a summary.
"""
import json, math, re, subprocess, sys, os, shutil
import numpy as np
import soundfile as sf

# Pause targets in ms (lo, hi) per punctuation class. Brief targets, plus three classes
# the brief did not list: dash, ellipsis and abbreviation (justification in README).
TARGETS = {
    "comma": (150, 250),
    "semicolon": (300, 400),
    "period": (450, 650),
    "paragraph": (700, 900),
    "scene": (1100, 1300),
    "dash": (200, 350),
    "ellipsis": (350, 550),
    "abbrev": (0, 60),
    "breath": (120, 220),   # PauseShaper's inserted mid-sentence breath (not punctuation in the text)
}
SILENCE_DB = -50.0      # frame RMS below this is silence
MIN_SILENCE_MS = 60     # shorter dips are articulation, not pauses
MISPLACED_MS = 100      # a pause this long with no punctuation is misplaced
RUNON_SEC = 6.0         # speech with no >=120ms breath for this long is a run-on
ABBREV = {"mr", "mrs", "ms", "dr", "st", "e.g", "i.e", "p.m", "a.m", "vs", "etc"}


def frame_db(x, sr, win=0.02, hop=0.01):
    w, h = int(win * sr), int(hop * sr)
    n = max(0, (len(x) - w) // h + 1)
    out = np.empty(n)
    for i in range(n):
        seg = x[i * h:i * h + w]
        out[i] = 20 * math.log10(max(float(np.sqrt(np.mean(seg * seg))), 1e-9))
    return out, h


def silences(x, sr):
    db, h = frame_db(x, sr)
    quiet = db < SILENCE_DB
    res, i = [], 0
    while i < len(quiet):
        if quiet[i]:
            j = i
            while j < len(quiet) and quiet[j]:
                j += 1
            ms = (j - i) * h / sr * 1000
            if ms >= MIN_SILENCE_MS:
                res.append((i * h, j * h, ms))
            i = j
        else:
            i += 1
    return res, db, h


def classify(punct, token_text, has_break=False):
    p = punct
    if "\u2014" in token_text or "\u2013" in token_text:
        return "dash"          # engine tokenizes "gate\u2014and" as one word; the pause is inside it
    t = token_text.lower().rstrip(".")
    if "." in punct and t in ABBREV:
        return "abbrev"
    if "\u2026" in p or ".." in p:
        return "ellipsis"
    if "\u2014" in p or "\u2013" in p or "--" in p or re.search(r"\s-\s|^-$", p):
        return "dash"
    if ";" in p or ":" in p:
        return "semicolon"
    if any(c in p for c in ".!?"):
        return "period"
    if "," in p or "(" in p or ")" in p:
        return "comma"
    return "breath" if has_break else "none"


def group_words(ssml, callbacks):
    """willSpeakRange ranges index the SSML string handed to the synthesizer (not speechString);
    a callback's frame is the word ONSET, within ~10 ms of the end of any silence before it.
    Returns [{text, frame, punct}] where punct = the non-word characters between this word and
    the next (SSML tags stripped)."""
    seen, cbs = set(), []
    for c in sorted(callbacks, key=lambda c: (c["loc"], c["frame"])):
        if c["loc"] in seen:
            continue
        seen.add(c["loc"])
        t = ssml[c["loc"]:c["loc"] + c["len"]]
        if re.search(r"\w", t):
            cbs.append((c["loc"], c["loc"] + c["len"], t, c["frame"]))
    words = []
    for i, (s, e, t, f) in enumerate(cbs):
        nxt = cbs[i + 1] if i + 1 < len(cbs) else None
        between = re.sub(r"<[^>]*>", "", ssml[e:nxt[0]] if nxt else "")
        trail = re.search(r"[^\w%']*$", t).group(0)
        lead = re.match(r"^[^\w$]*", nxt[2]).group(0) if nxt else ""
        raw_between = ssml[e:nxt[0]] if nxt else ""
        words.append({"text": t, "frame": f, "punct": trail + between + lead, "brk": "<break" in raw_between})
    return words


def pitch_hz(x, sr, speech_mask_frames, h):
    # autocorrelation f0 over 40 ms windows in speech frames; median of voiced.
    w = int(0.04 * sr)
    lo, hi = int(sr / 400), int(sr / 70)
    vals = []
    for fi in range(0, len(speech_mask_frames), 5):
        if not speech_mask_frames[fi]:
            continue
        s = fi * h
        seg = x[s:s + w]
        if len(seg) < w:
            break
        seg = seg - seg.mean()
        if np.sqrt(np.mean(seg * seg)) < 0.01:
            continue
        ac = np.correlate(seg, seg, "full")[w - 1:]
        if ac[0] <= 0:
            continue
        ac = ac / ac[0]
        k = lo + int(np.argmax(ac[lo:hi]))
        if ac[k] > 0.4:
            vals.append(sr / k)
    return float(np.median(vals)) if vals else 0.0


def centroid_hz(x, sr, mask, h):
    n = 1024
    cs = []
    win = np.hanning(n)
    for fi in range(0, len(mask), 3):
        if not mask[fi]:
            continue
        seg = x[fi * h:fi * h + n]
        if len(seg) < n:
            break
        mag = np.abs(np.fft.rfft(seg * win))
        if mag.sum() <= 0:
            continue
        freqs = np.fft.rfftfreq(n, 1 / sr)
        cs.append(float((freqs * mag).sum() / mag.sum()))
    return float(np.mean(cs)) if cs else 0.0


def lufs(path):
    r = subprocess.run(["ffmpeg", "-nostats", "-i", path, "-af", "ebur128", "-f", "null", "-"],
                       capture_output=True, text=True)
    m = re.search(r"Summary:.*?I:\s+(-?[\d.]+) LUFS", r.stderr, re.S)
    return float(m.group(1)) if m else float("nan")


def norm_words(s):
    s = s.lower().replace("\u2019", "'")
    s = re.sub(r"[^a-z0-9' ]+", " ", s)
    return s.split()


def wer(ref, hyp):
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            cur = d[j]
            d[j] = min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
            prev = cur
    return d[len(hyp)] / max(1, len(ref))


def transcribe(wav, model):
    # -mc 0 / -nf: no cross-segment context, no temperature fallback; without them whisper-base
    # sometimes drops whole passages of identical audio (WER 0.41 vs 0.03 on the same text).
    base = wav[:-4] + ".16k"
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", wav, "-ar", "16000", "-ac", "1",
                    "-c:a", "pcm_s16le", base + ".wav"], check=True)
    subprocess.run(["whisper-cli", "-m", model, "-f", base + ".wav", "-l", "en", "-nt", "-np",
                    "-mc", "0", "-nf", "-otxt", "-of", base], check=True, capture_output=True)
    return open(base + ".txt").read()


def main():
    args = sys.argv[1:]
    run_json = args[0]
    model = None
    do_wer = "--no-wer" not in args
    if "--whisper-model" in args:
        model = args[args.index("--whisper-model") + 1]
    meta = json.load(open(run_json))
    wav = run_json[:-5] + ".wav"
    x, sr = sf.read(wav, dtype="float32")
    if x.ndim > 1:
        x = x[:, 0]
    sils, db, h = silences(x, sr)

    events = []   # (class, pause_ms, n_silences, label)
    misplaced, double, runon_spans = [], [], []
    utts = meta["utterances"]
    for k, u in enumerate(utts):
        spoken = u["spoken"]
        ws = group_words(u["ssml"], u["words"])
        last_frame = ws[-1]["frame"] if ws else u["startFrame"]
        for i in range(len(ws) - 1):
            a, b = ws[i], ws[i + 1]
            tok, punct = a["text"], a["punct"]
            cls = classify(punct, tok, a.get("brk", False))
            inside = [s for s in sils if a["frame"] <= s[0] < b["frame"] and s[0] < last_frame]
            total = sum(s[2] for s in inside)
            label = f"{tok}|{punct.strip()}|{b['text']}"
            if cls == "none":
                if total >= MISPLACED_MS:
                    misplaced.append((u["index"], label, round(total)))
            else:
                events.append((cls, total, len(inside), label))
                if len(inside) >= 2:
                    double.append((u["index"], label, [round(s[2]) for s in inside]))
        # boundary after this utterance: the silence run overlapping the join.
        if k + 1 < len(utts):
            nxt = utts[k + 1]
            # silences() works on 20 ms windows, so a run can end up to one window
            # before the true join; pad by a window or back-to-back joins read as 0.
            pad = int(0.025 * sr)
            lo, hi = u["endFrame"] - pad, nxt["startFrame"] + pad
            run = [s for s in sils if s[0] <= hi and s[1] >= lo]
            ms = max((s[2] for s in run), default=0.0)
            kind = nxt["boundary"]
            cls = {"paragraph": "paragraph", "section": "paragraph", "scene": "scene", "none": "none"}.get(kind, "period")
            events.append((cls, ms, len(run), f"[{kind}] ...{u['text'].strip()[-24:]}"))

    # run-ons: stretches of speech with no >=120ms silence longer than RUNON_SEC.
    breaths = [s for s in sils if s[2] >= 120]
    edges = [0] + [b for s in breaths for b in (s[0], s[1])] + [len(x)]
    for i in range(0, len(edges) - 1, 2):
        span = (edges[i + 1] - edges[i]) / sr
        if span > RUNON_SEC:
            runon_spans.append((round(edges[i] / sr, 2), round(span, 2)))

    per = {}
    for cls, (lo, hi) in TARGETS.items():
        ev = [e for e in events if e[0] == cls]
        if not ev:
            continue
        ms = np.array([e[1] for e in ev])
        err = np.where(ms < lo, lo - ms, np.where(ms > hi, ms - hi, 0.0))
        per[cls] = {"n": len(ev), "median_ms": round(float(np.median(ms))), "p90_ms": round(float(np.percentile(ms, 90))),
                    "in_range_pct": round(float((err == 0).mean() * 100)), "mean_err_ms": round(float(err.mean())),
                    "target": [lo, hi]}
    all_err = [max(0, TARGETS[e[0]][0] - e[1], e[1] - TARGETS[e[0]][1]) for e in events if e[0] in TARGETS]
    total_silence_s = sum(s[2] for s in sils) / 1000

    mask = db > SILENCE_DB
    speech = x[: len(db) * h]
    sp_rms = float(np.sqrt(np.mean(np.concatenate([x[i * h:i * h + h] for i in np.where(mask)[0]]) ** 2))) if mask.any() else 0
    out = {
        "label": meta["label"], "voice": meta["voice"], "voiceQuality": meta["voiceQuality"],
        "rate": meta["rate"], "pitch": meta["pitch"], "volume": meta["volume"],
        "duration_s": round(len(x) / sr, 1), "silence_s": round(total_silence_s, 1),
        "silence_pct": round(total_silence_s / (len(x) / sr) * 100, 1),
        "per_class": per, "mean_err_ms": round(float(np.mean(all_err)), 1),
        "misplaced": len(misplaced), "misplaced_list": misplaced[:12],
        "double": len(double), "double_list": double[:12],
        "runons": len(runon_spans), "runon_list": runon_spans[:6],
        "lufs": round(lufs(wav), 1), "speech_rms_dbfs": round(20 * math.log10(max(sp_rms, 1e-9)), 1),
        "centroid_hz": round(centroid_hz(x, sr, mask, h)), "f0_hz": round(pitch_hz(x, sr, mask, h)),
    }
    if do_wer and model and shutil.which("whisper-cli"):
        ref = norm_words(" ".join(u["spoken"] for u in utts))
        hyp = norm_words(transcribe(wav, model))
        out["wer"] = round(wer(ref, hyp), 3)
        out["ref_words"] = len(ref)
    json.dump(out, open(run_json[:-5] + ".metrics.json", "w"), indent=1)

    print(f"== {out['label']}  voice={out['voice']}(q{out['voiceQuality']}) rate={out['rate']} pitch={out['pitch']} vol={out['volume']}")
    print(f"   {out['duration_s']}s audio, {out['silence_s']}s silence ({out['silence_pct']}%), LUFS {out['lufs']}, "
          f"speech RMS {out['speech_rms_dbfs']} dBFS, centroid {out['centroid_hz']} Hz, f0 {out['f0_hz']} Hz"
          + (f", WER {out['wer']}" if "wer" in out else ""))
    print(f"   {'class':10s} {'n':>3s} {'median':>7s} {'p90':>6s} {'target':>10s} {'inrange':>8s} {'err':>5s}")
    for c, v in per.items():
        print(f"   {c:10s} {v['n']:3d} {v['median_ms']:6d}ms {v['p90_ms']:5d}ms {str(tuple(v['target'])):>10s} {v['in_range_pct']:7d}% {v['mean_err_ms']:4d}ms")
    print(f"   mean pause error {out['mean_err_ms']} ms | misplaced {out['misplaced']} | double {out['double']} | run-ons {out['runons']}")
    for m in misplaced[:8]:
        print("     misplaced:", m)
    for d in double[:6]:
        print("     double:", d)


if __name__ == "__main__":
    main()

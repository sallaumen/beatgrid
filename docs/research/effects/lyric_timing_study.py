"""How well do Whisper line ends mark the last sung word, and does the wave correct them?

For each track: transcribe like the booth (whisper.cpp, pt, -ml 80, -sow, -oj), separate a vocal
foreground with librosa's REPET-SIM soft mask, and per line measure
  offset_err  - Whisper end_ms minus the real vocal offset near it (vocal RMS falls and stays low)
  gap_beats   - silence of the voice after that offset until the next vocal onset, in beats
  in_window   - whether the booth's throw window [end - 1 beat, end] contains the last vocal energy
Nothing is played aloud.
"""
import csv, json, os, subprocess, sys, tempfile
import numpy as np
import librosa

LIB = "/Users/tavano/Music/DJ/"
MODEL = os.path.expanduser("~/.cache/beatgrid/whisper/ggml-large-v3-turbo-q5_0.bin")
SR, HOP = 22050, 512
FPS = SR / HOP


def transcribe(path):
    with tempfile.TemporaryDirectory() as d:
        wav, prefix = f"{d}/a.wav", f"{d}/out"
        subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", path, "-ac", "1", "-ar", "16000", wav], check=True)
        subprocess.run(["whisper-cli", "-np", "-sns", "-m", MODEL, "-l", "pt", "-ml", "80", "-sow", "-oj", "-of", prefix, "-f", wav],
                       check=True, capture_output=True)
        data = json.load(open(prefix + ".json"))
    lines = []
    for seg in data["transcription"]:
        a, b = seg["offsets"]["from"], seg["offsets"]["to"]
        text = seg["text"].strip()
        if text and b - a <= 20_000:
            lines.append({"ms": a, "end_ms": b, "label": text})
    return lines


def vocal_rms(y):
    S_full, phase = librosa.magphase(librosa.stft(y, hop_length=HOP))
    S_filter = librosa.decompose.nn_filter(S_full, aggregate=np.median, metric="cosine",
                                           width=int(librosa.time_to_frames(2, sr=SR, hop_length=HOP)))
    S_filter = np.minimum(S_full, S_filter)
    mask_v = librosa.util.softmask(S_full - S_filter, 10 * S_filter, power=2)
    S_v = mask_v * S_full
    f = librosa.fft_frequencies(sr=SR)
    band = S_v[(f >= 200) & (f <= 4000)]
    return librosa.power_to_db((band ** 2).sum(axis=0) + 1e-10)


rows = []
for rel, bpm, dur in csv.reader(open(sys.argv[1]), delimiter="\t"):
    path = LIB + rel
    if int(dur) < 60_000:
        continue
    bpm = float(bpm)
    beat = 60 / bpm
    try:
        lines = transcribe(path)
    except subprocess.CalledProcessError as e:
        print("skip", rel, e, file=sys.stderr)
        continue
    y, _ = librosa.load(path, sr=SR, mono=True)
    v = vocal_rms(y)
    np.save(f"cache_{abs(hash(rel))}.npy", v)
    json.dump(lines, open(f"cache_{abs(hash(rel))}.json", "w"))
    n = len(v)
    # "voice present": within 12 dB of the loud vocal level of the track
    on = v > np.percentile(v, 90) - 12
    # smooth: ignore holes shorter than 120 ms
    k = int(0.12 * FPS)
    on = np.convolve(on.astype(float), np.ones(k) / k, "same") > 0.5
    for i, line in enumerate(lines):
        e = int(line["end_ms"] / 1000 * FPS)
        lo, hi = max(0, e - int(1.5 * FPS)), min(n - 1, e + int(1.5 * FPS))
        # real offset: last frame in the window that is voiced and followed by >= 200 ms unvoiced
        need = int(0.2 * FPS)
        # the voiced->unvoiced transition NEAREST to Whisper's end (not the last one in the window)
        cands = [j for j in range(lo, hi) if on[j] and not on[j + 1:j + 1 + need].any()]
        offset = min(cands, key=lambda j: abs(j - e)) if cands else None
        if offset is None:
            rows.append({"track": rel, "line": i, "found": False})
            continue
        # control: the same search around a point that is NOT a line end (2.3 s later)
        c = e + int(2.3 * FPS)
        cc = [j for j in range(max(0, c - int(1.5 * FPS)), min(n - 1, c + int(1.5 * FPS)))
              if on[j] and not on[j + 1:j + 1 + need].any()]
        control_ms = round(min(abs(j - c) for j in cc) / FPS * 1000) if cc else None
        nxt = np.where(on[offset + need:])[0]
        gap_s = (nxt[0] + need) / FPS if len(nxt) else None
        end_s = line["end_ms"] / 1000
        rows.append({
            "track": rel.split("/")[-1][:28], "line": i, "found": True, "bpm": bpm,
            "offset_err_ms": round((end_s - offset / FPS) * 1000),
            "gap_beats": gap_s and round(gap_s / beat, 2),
            "next_line_gap_beats": round((lines[i + 1]["ms"] / 1000 - end_s) / beat, 2) if i + 1 < len(lines) else None,
            "in_window": bool(end_s - beat <= offset / FPS <= end_s),
            "phrase_end": bool(gap_s and gap_s >= 2 * beat),
            "control_ms": control_ms,
        })
    print(rel, len(lines), "lines", file=sys.stderr, flush=True)

json.dump(rows, open(sys.argv[2], "w"), ensure_ascii=False, indent=1)

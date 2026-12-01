"""Refine Whisper line ends against the sung voice.

Usage: voice_gaps.py AUDIO LINES_JSON  ->  prints one JSON line {"lines": [...]}
Each input line {"ms", "end_ms", ["last_word_ms"], ...} gains, when the voice can be located:
  "voice_end_ms" - where the voice actually stops: with the last word's onset (Whisper DTW),
                   the first stop after it (up to 600 ms past Whisper's end); else the stop
                   nearest Whisper's end (+-600 ms)
  "gap_ms"       - how long the voice stays silent after that (until it sings again)
The voice is a REPET-SIM foreground (librosa nn_filter + soft mask), band 200 Hz-4 kHz:
repeating accompaniment (zabumba, triangle, sanfona riffs) is subtracted, the singer is not.
"""
import json
import sys

import librosa
import numpy as np

SR = 16000
HOP = 512
FPS = SR / HOP
SEARCH_S = 0.6
HOLD_S = 0.2  # unvoiced this long counts as the voice stopping
SMOOTH_S = 0.12


def voice_db(y):
    full, _ = librosa.magphase(librosa.stft(y, n_fft=2048, hop_length=HOP))
    width = int(librosa.time_to_frames(2, sr=SR, hop_length=HOP))
    rep = np.minimum(full, librosa.decompose.nn_filter(full, aggregate=np.median, metric="cosine", width=width))
    mask = librosa.util.softmask(full - rep, 10 * rep, power=2)
    freqs = librosa.fft_frequencies(sr=SR, n_fft=2048)
    band = (mask * full)[(freqs >= 200) & (freqs <= 4000)]
    return librosa.power_to_db((band ** 2).sum(axis=0) + 1e-10)


def voiced(db):
    on = db > np.percentile(db, 90) - 12
    k = max(1, int(SMOOTH_S * FPS))
    return np.convolve(on.astype(float), np.ones(k) / k, "same") > 0.5


def refine(lines, on):
    n, hold = len(on), int(HOLD_S * FPS)
    out = []
    for line in lines:
        line = dict(line)
        end = line.get("end_ms")
        if isinstance(end, int):
            e = int(end / 1000 * FPS)
            last = line.get("last_word_ms")
            word = int(last / 1000 * FPS) if isinstance(last, int) and last <= end else None
            lo = max(0, e - int(SEARCH_S * FPS)) if word is None else word
            hi = min(n - 1, e + int(SEARCH_S * FPS))
            stops = [j for j in range(lo, hi) if on[j] and not on[j + 1:j + 1 + hold].any()]
            if stops:
                # The last word is sung once: the voice stops at the first silence after it.
                stop = min(stops, key=lambda j: abs(j - e)) if word is None else stops[0]
                line["voice_end_ms"] = int(round((stop + 1) / FPS * 1000))
                again = np.where(on[stop + 1:])[0]
                if len(again):
                    line["gap_ms"] = int(round(again[0] / FPS * 1000))
        out.append(line)
    return out


def main(audio, lines_path):
    lines = json.load(open(lines_path))
    y, _ = librosa.load(audio, sr=SR, mono=True)
    print(json.dumps({"lines": refine(lines, voiced(voice_db(y)))}, ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])

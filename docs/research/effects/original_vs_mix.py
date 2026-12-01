"""Align each matched original against its place in a real DJ set and report what the DJ changed.

Subsequence DTW on chroma finds which part of the original was played and at what tempo; per aligned
frame we compare band energies (mix - original, dB, offset by the median so the master level cancels).
"""
import csv, json, sys
import numpy as np
import librosa

SR, HOP = 22050, 1024
FPS = SR / HOP
LIB = "/Users/tavano/Music/DJ/"
BANDS = {"low": (20, 150), "mid": (300, 3000), "high": (4000, 11000)}


def feats(y):
    S = np.abs(librosa.stft(y, n_fft=4096, hop_length=HOP)) ** 2
    f = librosa.fft_frequencies(sr=SR, n_fft=4096)
    bands = {k: librosa.power_to_db(S[(f >= lo) & (f < hi)].sum(axis=0) + 1e-10) for k, (lo, hi) in BANDS.items()}
    chroma = librosa.feature.chroma_stft(S=S, sr=SR, hop_length=HOP)
    return chroma, bands


report = []
for r in csv.reader(open(sys.argv[1]), delimiter="\t"):
    if not r[6]:
        continue
    mix_path, title, pos, s0, s1, bpm, rel, dur = r
    s0, s1 = int(s0) / 1000, int(s1) / 1000
    off = max(0, s0 - 30)
    ym, _ = librosa.load(mix_path, sr=SR, offset=off, duration=(s1 - s0) + 60)
    yo, _ = librosa.load(LIB + rel, sr=SR)
    cm, bm = feats(ym)
    co, bo = feats(yo)
    D, wp = librosa.sequence.dtw(X=co, Y=cm, subseq=True, metric="cosine")
    wp = wp[::-1]
    oi, mi = wp[:, 0], wp[:, 1]
    tempo_ratio = (oi[-1] - oi[0]) / max(1, (mi[-1] - mi[0]))
    cost = float(D[-1, mi[-1]] / len(wp))
    deltas = {k: bm[k][mi] - bo[k][oi] for k in BANDS}
    for k in deltas:
        deltas[k] = deltas[k] - np.median(deltas[k])
    # 2-second bins over mix time
    tmix = off + mi / FPS
    torig = oi / FPS
    bins = []
    for b0 in np.arange(tmix[0], tmix[-1], 2.0):
        sel = (tmix >= b0) & (tmix < b0 + 2)
        if sel.sum() < 3:
            continue
        d = {k: round(float(np.median(deltas[k][sel])), 1) for k in BANDS}
        if max(abs(v) for v in d.values()) >= 5:
            bins.append({"mix_s": round(float(b0), 0), "orig_s": round(float(np.median(torig[sel])), 0), **d})
    # what happened after the original's last aligned frame
    end_m = off + mi[-1] / FPS
    tail = ym[int((mi[-1] / FPS) * SR):int((mi[-1] / FPS + 6) * SR)]
    tail_db = librosa.amplitude_to_db(librosa.feature.rms(y=tail, hop_length=HOP)[0] + 1e-9, ref=np.max(np.abs(ym)) + 1e-9) if len(tail) else []
    entry = {
        "track": rel, "mix": title[:40], "orig_dur_s": int(dur) // 1000,
        "played_orig_from_s": round(float(torig[0]), 1), "played_orig_to_s": round(float(torig[-1]), 1),
        "mix_from_s": round(float(tmix[0]), 1), "mix_to_s": round(float(end_m), 1),
        "tempo_ratio_orig_per_mix": round(float(tempo_ratio), 3), "dtw_cost": round(cost, 3),
        "deviating_bins": bins,
        "tail_after_end_db": [round(float(x), 0) for x in tail_db[::4]] if len(tail_db) else [],
    }
    report.append(entry)
    print(json.dumps(entry, ensure_ascii=False), flush=True)

json.dump(report, open(sys.argv[2], "w"), ensure_ascii=False, indent=1)

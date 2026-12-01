"""Characterise what forró DJs do at each track boundary of real sets (no audio playback).

For every segment boundary: load +-25 s of the mix, find the real change point, then measure
  gap      - a dip of the full band to near-silence (the "respiro")
  width    - how long the old and new chroma coexist (cut vs blend)
  bands    - low (<150 Hz) and high (>4 kHz) share vs the song's own baseline before the change
  tail     - decay shape of the outgoing energy (abrupt / smooth fade / echo with repeats)
"""
import csv, json, sys
import numpy as np
import librosa

SR = 22050
HOP = 512
FPS = SR / HOP
rows = list(csv.reader(open(sys.argv[1]), delimiter="\t"))
by_mix = {}
for r in rows:
    by_mix.setdefault(r[0], []).append(r)


def band_share(S, freqs, lo, hi):
    band = S[(freqs >= lo) & (freqs < hi)].sum(axis=0)
    return band / (S.sum(axis=0) + 1e-9)


def echo_repeats(env, bpm, start):
    """Autocorrelation of the onset envelope right after the outgoing drop, at beat-fraction lags."""
    if not bpm:
        return None
    seg = env[start:start + int(4 * FPS)]
    if len(seg) < FPS * 2:
        return None
    seg = seg - seg.mean()
    ac = np.correlate(seg, seg, "full")[len(seg) - 1:]
    ac = ac / (ac[0] + 1e-9)
    best = None
    for frac in (0.5, 0.75, 1.0):
        lag = int(round(60 / bpm * frac * FPS))
        if lag < len(ac) - 2:
            v = ac[max(1, lag - 1):lag + 2].max()
            if best is None or v > best[1]:
                best = (frac, float(v))
    return best


out = []
for path, segs in by_mix.items():
    total = librosa.get_duration(path=path)
    for prev, cur in zip(segs, segs[1:]):
        t = int(cur[3]) / 1000
        off = max(0, t - 25)
        y, _ = librosa.load(path, sr=SR, mono=True, offset=off, duration=min(50, total - off))
        if len(y) < SR * 20:
            continue
        S = np.abs(librosa.stft(y, n_fft=2048, hop_length=HOP)) ** 2
        freqs = librosa.fft_frequencies(sr=SR, n_fft=2048)
        rms = librosa.power_to_db(S.sum(axis=0), ref=np.median(S.sum(axis=0)))
        chroma = librosa.feature.chroma_stft(S=S, sr=SR)
        env = librosa.onset.onset_strength(S=librosa.power_to_db(S), sr=SR)
        n = S.shape[1]
        # real change point: max chroma novelty within +-12 s of the segmenter's guess
        k = int(4 * FPS)
        nov = np.zeros(n)
        for i in range(k, n - k):
            a = chroma[:, i - k:i].mean(axis=1)
            b = chroma[:, i:i + k].mean(axis=1)
            nov[i] = 1 - np.dot(a, b) / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-9)
        c0 = int((t - off) * FPS)
        lo, hi = max(k, c0 - int(12 * FPS)), min(n - k, c0 + int(12 * FPS))
        cp = lo + int(np.argmax(nov[lo:hi])) if hi > lo else c0
        # gap: frames below -30 dB of the median within +-4 s
        w = rms[max(0, cp - int(4 * FPS)):cp + int(4 * FPS)]
        gap_s = float((w < -30).sum() / FPS)
        # width: frames where chroma is "between" old and new templates
        A = chroma[:, max(0, cp - int(15 * FPS)):max(1, cp - int(6 * FPS))].mean(axis=1)
        B = chroma[:, cp + int(6 * FPS):cp + int(15 * FPS)].mean(axis=1)
        def sim(v, T):
            return np.dot(v, T) / (np.linalg.norm(v) * np.linalg.norm(T) + 1e-9)
        smooth = np.stack([chroma[:, max(0, i - 20):i + 20].mean(axis=1) for i in range(n)], axis=1)
        diff = np.array([sim(smooth[:, i], A) - sim(smooth[:, i], B) for i in range(n)])
        span = np.where(np.abs(diff[max(0, cp - int(15 * FPS)):cp + int(15 * FPS)]) < 0.03)[0]
        width_s = float(len(span) / FPS)
        low = band_share(S, freqs, 20, 150)
        high = band_share(S, freqs, 4000, 11000)
        base = slice(max(0, cp - int(20 * FPS)), max(1, cp - int(8 * FPS)))
        pre = slice(max(0, cp - int(8 * FPS)), cp)
        low_drop = float(np.median(low[pre]) / (np.median(low[base]) + 1e-9))
        high_drop = float(np.median(high[pre]) / (np.median(high[base]) + 1e-9))
        # tail: how many seconds the outgoing energy takes to fall 20 dB from its pre-change level
        level = np.median(rms[pre])
        after = rms[cp:cp + int(6 * FPS)]
        fall = np.where(after < level - 20)[0]
        tail_s = float(fall[0] / FPS) if len(fall) else None
        bpm = float(prev[5]) or None
        echo = echo_repeats(env, bpm, cp)
        out.append({
            "mix": cur[1][:40], "pos": int(cur[2]), "at_s": round(off + cp / FPS, 1),
            "gap_s": round(gap_s, 2), "width_s": round(width_s, 1),
            "low_ratio_pre": round(low_drop, 2), "high_ratio_pre": round(high_drop, 2),
            "tail_s": tail_s and round(tail_s, 2), "bpm_out": bpm, "bpm_in": float(cur[5]) or None,
            "echo": echo and [echo[0], round(echo[1], 2)],
        })
        print(json.dumps(out[-1], ensure_ascii=False), flush=True)

json.dump(out, open(sys.argv[2], "w"), ensure_ascii=False, indent=1)

"""Conservative, bounded opening evidence in source time, independent of mix cues."""
import subprocess
import numpy as np

WINDOW_S = 48
FRAME_MS = 50
LEAD_MS = 200


def recorded_opening(path, rate, beats_ms):
    # Keep channels apart. Centre cancellation must never look like silence.
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0",
           "-t", str(WINDOW_S), "-ac", "2", "-ar", str(rate), "-f", "f32le", "-"]
    data = subprocess.run(cmd, capture_output=True, check=True).stdout
    return estimate(np.frombuffer(data, dtype="<f4").reshape(-1, 2), rate, beats_ms)


def estimate(pcm, rate, beats_ms):
    """Preserve the first audible event, even when it precedes the tracked pulse."""
    size = rate * FRAME_MS // 1000
    frames = len(pcm) // size
    if frames < 60 or not np.isfinite(pcm).all():
        return None
    audio = pcm[:frames*size].reshape(frames, size, -1)
    peaks = np.max(np.abs(audio), axis=(1, 2))
    levels = np.sqrt(np.max(np.mean(audio**2, axis=1), axis=1))
    audible = np.flatnonzero(peaks > .00003)
    if not audible.size:
        return None
    first = int(audible[0])
    start = max(0, first * size * 1000 // rate - LEAD_MS)
    # Even a single transient limits the skip. Require sustained sound after it.
    silence = start >= 500 and np.count_nonzero(levels[first:first+40] > .0001) >= 12
    change = change_point(audio, levels, rate, size, beats_ms)
    if change:
        # A later change is only a candidate. It cannot erase a safe earlier start.
        if silence and start < change["ms"]:
            change["silence_ms"] = start
        return change
    if silence:
        return evidence(start, beats_ms, "silence")
    return evidence(0, beats_ms, "original")


def evidence(ms, beats, reason):
    beat = next((int(b) for b in beats if b >= ms), None)
    return {"ms": ms, "beat_ms": beat, "reason": reason}


def change_point(audio, levels, rate, size, beats):
    """A break and a new rhythmic texture warrant a preview, never an automatic edit."""
    # Compare spectra only at boundaries followed by eight stable tracked beats.
    for index, beat in enumerate(beats[:-7]):
        if beat < 4000:
            continue
        if beat > 40000:
            break
        pulse = np.asarray(beats[index:index+8])
        intervals = np.diff(pulse)
        period = np.median(intervals)
        if not 250 <= period <= 1300 or max(abs(intervals - period)) > .18 * period:
            continue
        positions = np.rint(pulse * rate / (1000 * size)).astype(int)
        if positions[-1] + 4 >= len(levels):
            break
        at = positions[0]
        before = levels[at-70:at-20]
        after = levels[at:positions[-1]+3]
        floor = min(.003, .10 * np.percentile(after, 80))
        if floor < .0001 or np.count_nonzero(before > floor) < 4:
            continue
        # Trace the onset back from the beat, retaining the pickup and breath.
        breaks = [i for i in range(at+2, at-17, -1)
                  if levels[i] > floor and np.max(levels[i-8:i]) <= floor]
        if not breaks:
            continue
        edge = breaks[0]
        attacks = sum(np.max(levels[p-1:p+4]) > 1.35 * np.min(levels[p-4:p])
                      for p in positions)
        if attacks < 5:
            continue
        left = spectrum(audio[edge-60:edge-10])
        right = spectrum(audio[edge:positions[-1]])
        if np.dot(left, right) < .80:
            return evidence(int(edge * size * 1000 // rate) - LEAD_MS, beats, "change")
    return None


def spectrum(frames):
    bins = np.abs(np.fft.rfft(frames * np.hanning(frames.shape[1])[None, :, None], axis=1))
    profile = bins.mean(axis=(0, 2))
    return profile / max(1e-10, np.linalg.norm(profile))

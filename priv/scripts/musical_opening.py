"""Conservative, bounded opening evidence in source time, independent of mix cues."""
import subprocess
import numpy as np

WINDOW_S = 48
MAX_INTRO_S = 150
CONFIRM_S = 24
FRAME_MS = 50
LEAD_MS = 200
EARLY_CHANGE_MS = 10_000
LAST_CHANGE_MS = 40_000
SPLICE_FRAME_MS = 10
CONTEXT_FRAMES = 600  # six seconds at splice resolution


def recorded_opening(path, rate, beats_ms):
    pcm = read_stereo(path, rate, WINDOW_S)
    # Leave ordinary songs on the original budget. Only inspect more audio
    # after silence or an unusually narrow, dynamic programme introduction.
    if len(pcm) >= rate * WINDOW_S and extend_search(pcm, rate):
        pcm = read_stereo(path, rate, MAX_INTRO_S + CONFIRM_S)
    return estimate(pcm, rate, beats_ms)


def read_stereo(path, rate, seconds):
    # Keep channels apart. Centre cancellation must never look like silence.
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-i", path, "-map", "0:a:0",
           "-t", str(seconds), "-ac", "2", "-ar", str(rate), "-f", "f32le", "-"]
    data = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(data, dtype="<f4").reshape(-1, 2)


def stereo_profile(pcm, rate):
    seconds = pcm[:len(pcm)//rate * rate].reshape(-1, rate, 2)
    power = np.mean(seconds ** 2, axis=(1, 2))
    side = np.mean((seconds[:, :, 0] - seconds[:, :, 1]) ** 2, axis=1) * .25
    return power, side / np.maximum(power, 1e-12)


def extend_search(pcm, rate):
    if np.max(np.abs(pcm)) <= .00003:
        return True
    power, width = stereo_profile(pcm, rate)
    low, high = np.percentile(power, [10, 90])
    return (np.percentile(width, 90) < .001 and np.median(power) > 1e-6 and
            high > 25 * low)


def bass_fraction(pcm, rate):
    # One-second windows give one Hz per bin. Keep the analysis gain independent.
    mono = pcm.reshape(-1, rate, 2).mean(axis=2)
    spectrum = np.abs(np.fft.rfft(mono * np.hanning(rate), axis=1)) ** 2
    return spectrum[:, 40:141].sum(axis=1) / np.maximum(spectrum.sum(axis=1), 1e-12)


def video_opening(pcm, rate, beats):
    """Require a narrow programme, a sustained wide pickup and a new bass bed."""
    if (pcm.ndim != 2 or pcm.shape[1] != 2 or len(pcm) < (60 + CONFIRM_S) * rate
            or not extend_search(pcm[:rate*WINDOW_S], rate)):
        return None
    power, width = stereo_profile(pcm, rate)
    for at in range(60, min(MAX_INTRO_S, len(power) - CONFIRM_S) + 1):
        if not np.all(width[at:at+8] > .15) or np.min(power[at:at+8]) < 1e-5:
            continue
        # Allow a short stereo swell before the launch, but never a previous song.
        if np.max(width[:at-6]) >= .005 or np.median(power[:at-6]) < 1e-6:
            return None
        pulse = [beat for beat in beats if beat >= at * 1000][:16]
        if len(pulse) < 16 or pulse[0] - at*1000 > 750 or not stable(np.asarray(pulse)):
            return None
        bass = bass_fraction(pcm[:(at+CONFIRM_S)*rate], rate)
        if (np.percentile(bass[:at-6], 90) >= .2 or np.max(bass[at:at+8]) >= .1 or
                np.count_nonzero(bass[at+8:] > .3) < 8):
            return None
        return evidence(at * 1000 - LEAD_MS, beats, "video")
    return None


def estimate(pcm, rate, beats_ms):
    """Keep the original short-window evidence unless a long opening is proven."""
    if len(pcm) > WINDOW_S * rate:
        if not np.isfinite(pcm).all():
            return None
        video = video_opening(pcm, rate, beats_ms)
        if video:
            return video
        if np.max(np.abs(pcm[:WINDOW_S*rate])) > .00003:
            pcm = pcm[:WINDOW_S*rate]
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
        if change["ms"] < EARLY_CHANGE_MS:
            change = scene_boundary(audio, rate, beats_ms) or change
        # A later change is only a candidate. It cannot erase a safe earlier start.
        if silence and start < change["ms"]:
            change["silence_ms"] = start
        return change
    if silence and start <= MAX_INTRO_S * 1000:
        return evidence(start, beats_ms, "silence")
    return evidence(0, beats_ms, "original")


def evidence(ms, beats, reason):
    beat = next((int(b) for b in beats if b >= ms), None)
    return {"ms": ms, "beat_ms": beat, "reason": reason}


def stable(pulse):
    intervals = np.diff(pulse)
    period = np.median(intervals)
    return 250 <= period <= 1300 and max(abs(intervals - period)) <= .18 * period


def change_point(audio, levels, rate, size, beats):
    """A break and a new rhythmic texture warrant a preview, never an automatic edit."""
    # Compare spectra only at boundaries followed by eight stable tracked beats.
    for index, beat in enumerate(beats[:-7]):
        if beat < 4000:
            continue
        if beat > LAST_CHANGE_MS:
            break
        pulse = np.asarray(beats[index:index+8])
        if not stable(pulse):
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


def scene_boundary(audio, rate, beats):
    """Refine a review cue inside a programme. Never grant permission to skip it."""
    pcm = audio.reshape(-1, audio.shape[-1])
    if len(pcm) < 16 * rate or pcm.shape[1] != 2:
        return None

    # A short broadcast splice can disappear inside a single 50 ms analysis frame.
    # Use absolute sample indices so rounding at 11025 Hz never accumulates.
    frames_per_second = 1000 // SPLICE_FRAME_MS
    indices = np.arange(len(pcm) * frames_per_second // rate + 1)
    bounds = np.rint(indices * rate / frames_per_second).astype(int)
    power = np.mean(pcm[:bounds[-1]] ** 2, axis=1)
    levels = np.sqrt(np.add.reduceat(power, bounds[:-1]) / np.diff(bounds))
    reference = np.percentile(levels, 90)
    if reference < .001:
        return None

    quiet = levels < reference * .07
    edges = np.flatnonzero(quiet[:-1] & ~quiet[1:]) + 1
    grid = np.asarray(beats)
    for edge in edges:
        onset = int(edge) * SPLICE_FRAME_MS
        if not EARLY_CHANGE_MS <= onset <= LAST_CHANGE_MS or edge + CONTEXT_FRAMES > len(levels):
            continue
        if not quiet[edge-7:edge].all() or max(levels[edge:edge+10]) < .5 * reference:
            continue
        # Demand sustained new material and a nearby beat followed by a stable grid.
        if np.percentile(levels[edge:edge+CONTEXT_FRAMES], 20) < .15 * reference:
            continue
        offset = np.searchsorted(grid, onset)
        pulse = grid[offset:offset+8]
        if len(pulse) < 8 or not stable(pulse) or pulse[-1] * rate > len(pcm) * 1000:
            continue
        # A pickup after a long scene break may precede the next tracked beat.
        delay = pulse[0] - onset
        radio = delay <= LEAD_MS and broadcast_splice(pcm, bounds[edge], rate)
        if not radio:
            if delay > .75 * np.median(np.diff(pulse)):
                continue
            if not scene_after_break(audio, levels, quiet, edge, reference):
                continue
        # Start halfway through a short gap, at most 140 ms ahead of the pickup.
        gap = 0
        while gap < 28 and quiet[edge - 1 - gap]:
            gap += 1
        cue = onset - ((gap + 1) // 2) * SPLICE_FRAME_MS
        return evidence(cue, beats, "change")
    return None


def broadcast_splice(pcm, at, rate):
    def side_fraction(samples):
        side = (samples[:, 0] - samples[:, 1]) * .5
        return np.mean(side ** 2) / max(1e-12, np.mean(samples ** 2))

    # A nearly mono announcement giving way to sustained stereo, not a single pan.
    return (side_fraction(pcm[:at]) < .0001 and
            all(side_fraction(pcm[i:i+rate]) > .01 for i in range(at, at+4*rate, rate)))


def scene_after_break(audio, levels, quiet, edge, reference):
    # A quiet scene, an audible interlude, a long gap and a different spectral profile.
    if not quiet[edge-40:edge].all() or np.percentile(levels[:CONTEXT_FRAMES], 90) > .10 * reference:
        return False
    if np.percentile(levels[edge-CONTEXT_FRAMES:edge], 80) < .2 * reference:
        return False
    frame = round(edge * len(audio) / len(levels))
    return np.dot(spectrum(audio[frame-120:frame-10]), spectrum(audio[frame:frame+120])) < .70


def spectrum(frames):
    bins = np.abs(np.fft.rfft(frames * np.hanning(frames.shape[1])[None, :, None], axis=1))
    profile = bins.mean(axis=(0, 2))
    return profile / max(1e-10, np.linalg.norm(profile))

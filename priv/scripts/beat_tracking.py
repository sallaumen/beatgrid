"""Beat tracking shared by library analysis and cue detection, in source time."""
import librosa
import numpy as np
from scipy.ndimage import maximum_filter1d, median_filter

MIN_BEATS = 16


def local_tempo(envelope, sr, hop):
    """Accept two sustained rates, ignoring brief fills and octave changes."""
    # Pool a pair of fine frames for each autocorrelation sample. Generate
    # the tempogram only once and use its mean for the steady-clock prior.
    pooled = np.maximum.reduceat(envelope, np.arange(0, len(envelope), 2))
    fps = sr / (2 * hop)
    tg = librosa.feature.tempogram(onset_envelope=pooled, sr=sr, hop_length=2 * hop,
                                  win_length=int(8 * fps))
    options = dict(tg=tg, sr=sr, hop_length=2 * hop)
    coarse = float(librosa.feature.tempo(**options)[0])
    if len(pooled) < 16 * fps:
        return coarse, None
    rates = librosa.feature.tempo(**options, aggregate=None)
    low, high = np.percentile(rates, [10, 90])
    if not 1.10 <= high / low <= 1.75:
        return coarse, None
    # Require six seconds of consistent evidence at each rate. The median
    # filter keeps a single noisy estimate from changing the beat period.
    window = round(6 * fps)
    for rate in (low, high):
        close = np.abs(rates - rate) < .04 * rate
        if np.max(np.convolve(close, np.ones(window), "valid")) < .9 * window:
            return coarse, None
    smooth = median_filter(rates, size=round(fps) | 1, mode="nearest")
    if smooth.min() < .90 * low or smooth.max() > 1.1 * high:
        return coarse, None
    return coarse, np.repeat(smooth, 2)[:len(envelope)]


def missed_pulse(envelope, frames, fps):
    """Only double a slow clock when the intervening strokes are just as strong."""
    if len(frames) < MIN_BEATS or np.median(np.diff(frames)) < fps * 60 / 90:
        return False
    levels = maximum_filter1d(envelope, size=5)
    middle = levels[(frames[:-1] + frames[1:]) // 2]
    reference = np.median(levels[frames])
    return (reference > 0 and np.percentile(middle, 20) > .65 * reference
            and np.median(middle) > .9 * reference)


def track_frames(envelope, sr, hop, coarse, local):
    args = dict(onset_envelope=envelope, sr=sr, hop_length=hop)
    if local is None:
        _, frames = librosa.beat.beat_track(**args, start_bpm=coarse, tightness=400)
        if missed_pulse(envelope, frames, sr / hop):
            doubled = 120 * sr / (hop * np.median(np.diff(frames)))
            _, frames = librosa.beat.beat_track(**args, bpm=doubled, tightness=400)
        return frames

    # Global trimming can discard the tail of a faster passage. Trim to
    # supported attacks at both ends using the local onset envelope instead.
    _, frames = librosa.beat.beat_track(**args, bpm=local, trim=False)
    if not len(frames):
        return frames
    levels = maximum_filter1d(envelope, size=5)[frames]
    supported = np.flatnonzero(levels > .20 * np.median(levels))
    return frames[supported[0]:supported[-1] + 1] if supported.size else frames[:0]


def tempo_and_beats(y, sr):
    """Track at ~12 ms at both sample rates. Measure the most frequent pulse
    from actual intervals so BPM is not quantized to autocorrelation lags.
    """
    hop = round(sr * 256 / 22050)
    # A median across frequency bands rejects small fluctuations of held tones.
    envelope = librosa.onset.onset_strength(y=y, sr=sr, hop_length=hop, n_fft=hop * 8,
                                            aggregate=np.median)
    if not envelope.size or np.max(envelope) < .05:
        return 0.0, np.array([])
    coarse, local = local_tempo(envelope, sr, hop)
    frames = track_frames(envelope, sr, hop, coarse, local)

    # A few bits of background noise are not support for a beat. Measure
    # local peaks relative to typical tracked hits so quiet recordings keep
    # their grid. Limit rejection to very low levels (-70 dBFS or below).
    samples = frames * hop
    peaks = np.array([np.max(np.abs(y[max(0, i - 4 * hop):i + 4 * hop]), initial=0)
                      for i in samples])
    if peaks.size:
        floor = min(10 ** (-70 / 20), np.median(peaks) * .001)
        samples = samples[peaks > floor]
    beats = np.asarray(samples) / sr
    if not len(beats):
        return 0.0, beats
    intervals = np.diff(beats)
    if len(intervals) < MIN_BEATS:
        return coarse, beats
    typical = np.median(intervals)
    # Narrow the band on a confirmed rate change to avoid averaging two tempi.
    tolerance = .07 if local is not None else .15
    steady = intervals[np.abs(intervals - typical) < tolerance * typical]
    return (60.0 / steady.mean() if len(steady) >= MIN_BEATS // 2 else coarse), beats

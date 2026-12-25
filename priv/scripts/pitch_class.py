"""Shared offline key estimator for files and windows of a recorded set."""

import librosa
import numpy as np


def has_pitch(y):
    """Require a narrow spectral peak in at least three analysis frames.

    Chroma normalizes each frame and can assign even white noise a winning key.
    A uniform broadband frame puts about 0.1% of its power in each FFT bin.
    The 3% threshold is deliberately below the weakest tested isolated triad.
    """
    size = 2048
    if len(y) < size:
        return False
    frames = np.lib.stride_tricks.sliding_window_view(y, size)[::size // 2]
    window = np.hanning(size)
    supported = 0
    weights = window / window.sum()
    for start in range(0, len(frames), 64):
        block = frames[start:start + 64]
        # Subtracting an unweighted mean before tapering can turn an
        # off-center transient into a dominant DC component.
        centered = block - (block * weights).sum(axis=1, keepdims=True)
        power = np.abs(np.fft.rfft(centered * window, axis=1)) ** 2
        supported += np.count_nonzero(power[:, 3:].max(axis=1) > .03 * power.sum(axis=1))
        if supported >= 3:
            return True
    return False


# Krumhansl-Schmuckler key profiles (index 0 = tonic).
MAJOR = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
MINOR = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])


def best_key(profile, chroma_mean):
    cors = [np.corrcoef(np.roll(profile, i), chroma_mean)[0, 1] for i in range(12)]
    i = int(np.argmax(cors))
    return i, cors[i]


def measure(y, sr):
    if not has_pitch(y):
        return None, None
    chroma_mean = librosa.feature.chroma_cqt(y=y, sr=sr).mean(axis=1)
    if not np.isfinite(chroma_mean).all() or np.ptp(chroma_mean) == 0:
        return None, None
    maj_i, maj_c = best_key(MAJOR, chroma_mean)
    min_i, min_c = best_key(MINOR, chroma_mean)
    return (maj_i, 1) if maj_c >= min_c else (min_i, 0)

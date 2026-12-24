#!/usr/bin/env python3
"""Local BPM + key + beat analysis for one audio file. Prints JSON {bpm, key, mode, beats}.

bpm is null when no pulse was found, key and mode when nothing sounds.

key is a pitch class (0=C … 11=B), mode is 1=major / 0=minor — matching the
Beatgrid.Soundcharts.Camelot.from_key/2 convention. Key is estimated with the
Krumhansl-Schmuckler profiles correlated against the mean chroma vector.
"""
import sys
import json
import warnings

warnings.filterwarnings("ignore")

import numpy as np
import librosa

# Krumhansl-Schmuckler key profiles (index 0 = tonic).
MAJOR = np.array([6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88])
MINOR = np.array([6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17])


def best_key(profile, chroma_mean):
    cors = [np.corrcoef(np.roll(profile, i), chroma_mean)[0, 1] for i in range(12)]
    i = int(np.argmax(cors))
    return i, cors[i]


# librosa's beat_track reports its tempo as a whole autocorrelation lag at hop 512: at 22050 Hz
# neighbouring tempos are 3-7% apart, so every BPM it gives sits on one of a few steps (all 622 of
# the DJ's records came out on 23 values; one played at 148 was stored as 152). The beats it then
# tracks are placed on a finer grid and follow the record; their mean interval is the tempo.
FINE_HOP = 256
FINE_TIGHTNESS = 400  # hold the coarse tempo's octave and a steady pulse while tracking
MIN_BEATS = 16


def tempo_and_beats(y, sr):
    """The record's tempo to a tenth of a BPM and the beats it was tracked on (seconds): beats
    tracked at hop 256 from librosa's coarse tempo, the tempo the mean of their intervals (a dropped
    or doubled beat left out). The beats follow a live band's drift; the booth reads them for its
    grid. Falls back to the coarse tempo when too few beats are found."""
    coarse, _ = librosa.beat.beat_track(y=y, sr=sr)
    coarse = float(np.atleast_1d(coarse)[0])
    if coarse <= 0:
        return coarse, np.array([])
    envelope = librosa.onset.onset_strength(y=y, sr=sr, hop_length=FINE_HOP)
    _, beats = librosa.beat.beat_track(onset_envelope=envelope, sr=sr, hop_length=FINE_HOP,
                                       start_bpm=coarse, tightness=FINE_TIGHTNESS, units="time")
    intervals = np.diff(beats)
    if len(intervals) < MIN_BEATS:
        return coarse, beats
    typical = np.median(intervals)
    steady = intervals[(intervals > 0.85 * typical) & (intervals < 1.15 * typical)]
    return (60.0 / steady.mean() if len(steady) >= MIN_BEATS // 2 else coarse), beats


def precise_bpm(y, sr):
    return tempo_and_beats(y, sr)[0]


def analyze(path):
    y, sr = librosa.load(path, mono=True)

    tempo, beats = tempo_and_beats(y, sr)
    bpm = round(tempo, 2)

    chroma_mean = librosa.feature.chroma_cqt(y=y, sr=sr).mean(axis=1)
    maj_i, maj_c = best_key(MAJOR, chroma_mean)
    min_i, min_c = best_key(MINOR, chroma_mean)
    key, mode = (maj_i, 1) if maj_c >= min_c else (min_i, 0)
    if np.isnan(min_c):  # silence has a flat chroma, which correlates with no key
        key, mode = None, None

    return {"bpm": bpm or None, "key": key, "mode": mode, "beats": [int(round(b * 1000)) for b in beats]}


if __name__ == "__main__":
    print(json.dumps(analyze(sys.argv[1])))

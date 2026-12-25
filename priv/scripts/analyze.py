#!/usr/bin/env python3
"""Local BPM + key + beat analysis for one audio file. Prints JSON {bpm, key, mode, beats}.

bpm is null when no pulse was found, key and mode when pitch evidence is missing.

key is a pitch class (0=C … 11=B), mode is 1=major / 0=minor — matching the
Beatgrid.Soundcharts.Camelot.from_key/2 convention. Key is estimated with the
Krumhansl-Schmuckler profiles correlated against the mean chroma vector.
"""
import sys
import json
import warnings

warnings.filterwarnings("ignore")

import librosa

from beat_tracking import tempo_and_beats
from pitch_class import measure


def precise_bpm(y, sr):
    return tempo_and_beats(y, sr)[0]


def analyze(path):
    y, sr = librosa.load(path, mono=True)

    tempo, beats = tempo_and_beats(y, sr)
    bpm = round(tempo, 2)

    key, mode = measure(y, sr)
    return {"bpm": bpm or None, "key": key, "mode": mode, "beats": [int(round(b * 1000)) for b in beats]}


if __name__ == "__main__":
    print(json.dumps(analyze(sys.argv[1])))

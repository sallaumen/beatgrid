"""Regression checks for the tempo and key the analyzer stores."""
import json
import os
import tempfile
import unittest
import wave

import numpy as np

from analyze import analyze, precise_bpm, tempo_and_beats

SR = 22050
# librosa's coarse tempo at hop 512 can only be 60 * SR / 512 / lag.
COARSE_STEPS = [60 * SR / 512 / lag for lag in range(10, 60)]


def band(bpm, seconds=60):
    """A drum on every beat and a softer one on its last sixteenth, the noise bursts a band strikes."""
    y = np.zeros(int(seconds * SR))
    rng = np.random.default_rng(1)
    beat, t = 60 / bpm, 0.37
    while t < seconds - 1:
        start = int(t * SR)
        y[start:start + 300] += rng.normal(0, 0.5, 300) * np.exp(-np.arange(300) / 60)
        start = int((t + 0.75 * beat) * SR)
        y[start:start + 200] += rng.normal(0, 0.25, 200) * np.exp(-np.arange(200) / 40)
        t += beat
    return y


class PreciseTempoTest(unittest.TestCase):
    def test_a_tempo_between_the_coarse_steps_is_found_to_a_tenth(self):
        for bpm in (93.96, 100.0, 117.0, 126.05):
            with self.subTest(bpm=bpm):
                found = precise_bpm(band(bpm), SR)
                self.assertAlmostEqual(found, bpm, delta=0.2)

    def test_it_is_not_stuck_on_the_coarse_steps(self):
        found = precise_bpm(band(93.96), SR)
        self.assertGreater(min(abs(found - step) for step in COARSE_STEPS), 0.5)

    def test_the_beats_follow_the_record(self):
        bpm, beats = tempo_and_beats(band(93.96), SR)
        period = 60 / 93.96
        self.assertGreater(len(beats), 0.9 * 58 / period)
        # Each tracked beat is on a drum stroke: 0.37 s plus whole beats, within a hop or two.
        offsets = [(b - 0.37) / period for b in beats]
        self.assertLess(max(abs(o - round(o)) * period for o in offsets), 0.03)


class UnknownTest(unittest.TestCase):
    def analyzed(self, y):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "São João.wav")
            with wave.open(path, "wb") as out:
                out.setparams((1, 2, SR, 0, "NONE", ""))
                out.writeframes((y * 32000).astype("<i2").tobytes())
            return json.loads(json.dumps(analyze(path), allow_nan=False))

    def test_silence_has_no_tempo_and_no_key(self):
        self.assertEqual(self.analyzed(np.zeros(10 * SR)),
                         {"bpm": None, "key": None, "mode": None, "beats": []})

    def test_a_held_note_has_no_tempo_and_keeps_its_key(self):
        found = self.analyzed(0.3 * np.sin(2 * np.pi * 440 * np.arange(10 * SR) / SR))
        self.assertIsNone(found["bpm"])
        self.assertEqual(found["key"], 9)


if __name__ == "__main__":
    unittest.main()

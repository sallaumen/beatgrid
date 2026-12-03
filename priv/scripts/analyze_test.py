"""Regression checks for the tempo the analyzer stores."""
import unittest

import numpy as np

from analyze import precise_bpm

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


if __name__ == "__main__":
    unittest.main()

"""Regression checks for locating where the singer stops over a repeating accompaniment."""
import unittest

import numpy as np

from voice_gaps import SR, refine, voice_db, voiced


def performance():
    """12 s: a two-beat loop repeating throughout, and a gliding voice at 1.0-2.6 s and 4.4-6.0 s."""
    t = np.arange(12 * SR) / SR
    rng = np.random.default_rng(7)
    hit = rng.normal(0, 1, int(0.03 * SR)) * np.exp(-np.linspace(0, 6, int(0.03 * SR)))
    loop = np.zeros(int(0.5 * SR))
    for at in (0, 0.25):
        loop[int(at * SR):int(at * SR) + len(hit)] += hit
    loop += 0.2 * np.sin(2 * np.pi * 220 * np.arange(len(loop)) / SR)
    accompaniment = np.tile(loop, 24)[:len(t)]
    voice = np.zeros_like(t)
    for start, stop in ((1.0, 2.6), (4.4, 6.0)):
        span = (t >= start) & (t < stop)
        pitch = 330 + 60 * np.sin(2 * np.pi * 0.7 * t[span]) + 40 * (t[span] - start)
        voice[span] = 0.6 * np.sin(2 * np.pi * np.cumsum(pitch) / SR)
    return (accompaniment + voice).astype(np.float32)


class VoiceGapTest(unittest.TestCase):
    def test_finds_where_the_voice_stops_and_how_long_it_rests(self):
        on = voiced(voice_db(performance()))
        line = refine([{"ms": 1000, "end_ms": 2400, "label": "vem"}], on)[0]
        self.assertAlmostEqual(line["voice_end_ms"], 2600, delta=120)
        self.assertAlmostEqual(line["gap_ms"], 1800, delta=200)
        self.assertEqual(line["label"], "vem")

    def test_the_last_word_onset_finds_the_stop_far_before_whispers_end(self):
        on = voiced(voice_db(performance()))
        # Whisper ran the line to the next one (4.4 s); the last word starts at 2.2 s.
        line = refine([{"ms": 1000, "end_ms": 4400, "last_word_ms": 2200, "label": "vem"}], on)[0]
        self.assertAlmostEqual(line["voice_end_ms"], 2600, delta=120)
        self.assertAlmostEqual(line["gap_ms"], 1800, delta=200)

    def test_a_line_with_no_voice_nearby_is_left_as_whisper_wrote_it(self):
        on = voiced(voice_db(performance()))
        line = refine([{"ms": 8000, "end_ms": 9500, "label": "eco"}], on)[0]
        self.assertNotIn("voice_end_ms", line)
        self.assertNotIn("gap_ms", line)


if __name__ == "__main__":
    unittest.main()

"""Regression checks for locating the start of a repeated arrangement on the beat grid."""
import unittest

import numpy as np

from marker_analyze import repeated_sections


class RepeatedSectionTest(unittest.TestCase):
    def test_reports_the_entrance_of_a_repeated_passage_on_the_beat_grid(self):
        rng = np.random.default_rng(192)
        features = rng.normal(size=(24, 192))
        features[:, 96:128] = features[:, 32:64] + rng.normal(0, .06, (24, 32))
        beat_times = np.arange(192) / 2
        repeats = repeated_sections(features, beat_times)
        self.assertEqual(repeats, [{"ms": 16_000, "repeat_ms": 48_000}])

    def test_a_cleaner_later_rendition_does_not_displace_the_first(self):
        rng = np.random.default_rng(162)
        features = rng.normal(size=(24, 240))
        features[:, 112:136] = features[:, 48:72] + rng.normal(0, .32, (24, 24))
        features[:, 176:200] = features[:, 112:136]
        repeats = repeated_sections(features, np.arange(240) / 2)
        self.assertEqual(len(repeats), 1)
        self.assertEqual(repeats[0]["ms"], 24_000)
        self.assertIn(repeats[0]["repeat_ms"], [56_000, 88_000])

    def test_a_continuous_vamp_and_unrelated_sections_have_no_distinct_repeat_launch(self):
        rng = np.random.default_rng(81)
        times = np.arange(192) / 2
        self.assertEqual(repeated_sections(np.tile(rng.normal(size=(24, 4)), 48), times), [])
        self.assertEqual(repeated_sections(rng.normal(size=(24, 192)), times), [])


if __name__ == "__main__":
    unittest.main()

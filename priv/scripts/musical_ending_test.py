"""Mix-out decisions on quarter-second RMS and peak envelopes (dBFS)."""
import unittest

from musical_ending import mix_out


class MusicalEndingTest(unittest.TestCase):
    beats = list(range(0, 20_000, 500))

    def select(self, levels, peaks=None):
        return mix_out(levels, peaks or [level+3 for level in levels], 0, 20_000, self.beats)

    def test_real_fade_on_a_tracked_beat(self):
        levels = [-12] * 52 + [-12 - i for i in range(28)]
        self.assertEqual(self.select(levels), (15_500, 7.0))

    def test_constant_level_and_hard_end_offer_no_mix_out(self):
        self.assertEqual(self.select([-12] * 80), (None, None))
        self.assertEqual(self.select([-12] * 52 + [-100] * 28), (None, None))

    def test_quiet_reprise_and_one_last_sharp_hit_keep_their_ending(self):
        lull = [-12] * 52 + [-32] * 12 + [-57] * 8 + [-31] * 7 + [-65]
        self.assertEqual(self.select(lull), (None, None))
        fade = [-12] * 52 + [-12 - i for i in range(28)]
        peaks = [value+3 for value in fade]
        peaks[-5] = -6
        self.assertEqual(self.select(fade, peaks), (None, None))

    def test_a_held_chord_and_a_fade_cut_short_keep_their_ending(self):
        held = [-12] * 52 + [-18, -24] + [-28] * 22 + [-60] * 4
        self.assertEqual(self.select(held), (None, None))
        cut_short = [-12] * 52 + [hit - 3*second/4 for second in range(7) for hit in (-20, -24, -22, -26)]
        self.assertEqual(self.select(cut_short), (None, None))

    def test_no_beat_no_early_launch(self):
        levels = [-12] * 52 + [-12 - i for i in range(28)]
        self.assertEqual(mix_out(levels, levels, 0, 20_000, []), (None, None))


if __name__ == "__main__":
    unittest.main()

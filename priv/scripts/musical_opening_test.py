import unittest
import numpy as np

from musical_opening import estimate

RATE = 11025
BEATS = list(range(6000, 14500, 500))


def tone(seconds, gain=.1):
    return gain * np.sin(np.arange(seconds * RATE) * 2 * np.pi * 220 / RATE)


class OpeningTest(unittest.TestCase):
    def test_leading_silence_keeps_a_pickup_before_the_first_beat(self):
        y = np.r_[np.zeros(5 * RATE), tone(10)]
        self.assertEqual(estimate(y, RATE, BEATS),
                         {"ms": 4797, "beat_ms": 6000, "reason": "silence"})

    def test_quiet_solo_progressive_and_unaccompanied_onsets_are_protected(self):
        for start in (tone(5), tone(5, .0004), tone(5) * np.linspace(0, 1, 5*RATE),
                      np.tile(np.r_[tone(1)[:8000], np.zeros(3025)], 5)):
            self.assertEqual(estimate(np.r_[start, tone(10)], RATE, BEATS)["ms"], 0)

    def test_empty_silent_or_short(self):
        for y in (np.array([]), np.zeros(8 * RATE), tone(1)):
            self.assertIsNone(estimate(y, RATE, []))

    def test_speech_like_bursts_then_a_break_and_a_new_pulse_only_offer_review(self):
        rng = np.random.default_rng(27)
        speech = rng.normal(0, .03, 5 * RATE) * (np.arange(5 * RATE) % 4400 < 2700)
        launch = np.tile(np.r_[tone(1)[:1800], np.zeros(3712)], 18)
        y = np.r_[speech, np.zeros(RATE), launch]
        point = estimate(y, RATE, BEATS)
        self.assertEqual(point["reason"], "change")
        self.assertTrue(5500 <= point["ms"] < 6000)
        self.assertEqual(estimate(y, RATE, [])["ms"], 0)

    def test_later_change_does_not_hide_a_verified_silent_prefix(self):
        rng = np.random.default_rng(27)
        pickup = rng.normal(0, .03, 3 * RATE)
        launch = np.tile(np.r_[tone(1)[:1800], np.zeros(3712)], 18)
        y = np.r_[np.zeros(2 * RATE), pickup, np.zeros(RATE), launch]
        point = estimate(y, RATE, BEATS)
        self.assertEqual(point["reason"], "change")
        self.assertTrue(5500 <= point["ms"] < 6000)
        self.assertEqual(point.get("silence_ms"), 1799)
        y[100] = .02
        self.assertNotIn("silence_ms", estimate(y, RATE, BEATS))

    def test_a_single_click_or_opposite_polarity_pickup_prevents_auto_skip(self):
        y = np.r_[np.zeros(5 * RATE), tone(10)]
        y[400] = .3
        for audio in (y, np.column_stack((tone(15), -tone(15)))):
            self.assertNotEqual(estimate(audio, RATE, BEATS)["reason"], "silence")


class SceneReviewTest(unittest.TestCase):
    def scene(self, radio, gap, stereo=True):
        rng = np.random.default_rng(54)
        # The first false opening has a genuine pulse, but belongs to the programme.
        intro = rng.normal(0, .03 if radio else .004, 5 * RATE)
        pulse = np.tile(np.r_[tone(1)[:1800], np.zeros(3712)], 22)
        bed = np.r_[intro, np.zeros(RATE), pulse, tone(2), np.zeros(round(gap * RATE))]
        before = np.column_stack((bed, bed))
        if not radio:
            before[:, 1] *= .5
        t = np.arange(RATE * 8) / RATE
        voice = .16 * np.sin(2 * np.pi * 650 * t)
        other = .12 * np.sin(2 * np.pi * 880 * t) if stereo else voice
        after = np.column_stack((voice, other))
        return np.vstack((before, after)), len(bed) * 1000 / RATE

    def test_mono_programme_then_wide_music_keeps_pickup_in_short_gap(self):
        audio, onset = self.scene(True, .12)
        beats = BEATS + list(range(round(onset + 90), 24000, 500))
        for gain in (1, .25):
            point = estimate(audio * gain, RATE, beats)
            self.assertEqual(point["reason"], "change")
            self.assertAlmostEqual(point["ms"], onset - 60, delta=12)
            self.assertEqual(point["beat_ms"], beats[len(BEATS)])
            self.assertNotIn("silence_ms", point)

    def test_quiet_scene_with_an_earlier_jingle_and_a_long_break(self):
        audio, onset = self.scene(False, .8)
        for delay in (70, 320):
            beats = BEATS + list(range(round(onset + delay), 24500, 500))
            point = estimate(audio, RATE, beats)
            self.assertEqual(point["reason"], "change")
            self.assertAlmostEqual(point["ms"], onset - 140, delta=12)
            self.assertEqual(point["beat_ms"], beats[len(BEATS)])

    def test_no_promotion_on_width_alone_or_without_tracked_pulse(self):
        for gap, wide, grid in [(0, True, True), (.12, False, True), (.12, True, False)]:
            audio, onset = self.scene(True, gap, wide)
            beats = BEATS + (list(range(round(onset + 90), 24000, 500)) if grid else [])
            point = estimate(audio, RATE, beats)
            self.assertLess(point["ms"], 6000)

    def test_refining_a_scene_never_extends_the_automatic_silent_prefix(self):
        audio, onset = self.scene(False, .8)
        audio[:RATE] = 0
        beats = BEATS + list(range(round(onset + 100), 24500, 500))
        point = estimate(audio, RATE, beats)
        self.assertEqual(point["reason"], "change")
        self.assertAlmostEqual(point["ms"], onset - 140, delta=12)
        self.assertLess(point["silence_ms"], 1000)

    def test_a_short_stereo_pan_in_a_mono_performance_keeps_the_first_candidate(self):
        audio, onset = self.scene(True, .12)
        tail = round(onset * RATE / 1000) + RATE
        audio[tail:, 1] = audio[tail:, 0]
        beats = BEATS + list(range(round(onset + 90), 24000, 500))
        self.assertLess(estimate(audio, RATE, beats)["ms"], 6000)


class LongVideoTest(unittest.TestCase):
    def scene(self, length=87, mono_music=False, wide_seconds=10, bass=True):
        rng = np.random.default_rng(17)
        # Narrow, dynamic programme sound. A short wide lead precedes the bass.
        prefix = rng.normal(0, .04, (length, RATE))
        prefix[::3] *= .04
        if mono_music:
            prefix += .1 * np.sin(np.arange(RATE) * 2 * np.pi * 90 / RATE)
        mono = np.repeat(prefix.reshape(-1, 1), 2, axis=1)
        pickup = rng.normal(0, .07, (RATE * wide_seconds, 2))
        song = rng.normal(0, .04, (RATE * 24, 2))
        if bass:
            song += .12 * np.sin(np.arange(len(song)) * 2 * np.pi * 100 / RATE)[:, None]
        return np.vstack((mono, pickup, song)).astype('f'), list(range(length*1000+150, (length+30)*1000, 460))

    def test_video_uses_the_wide_pickup_not_the_later_bass(self):
        for seconds in (72, 119):
            pcm, beats = self.scene(seconds)
            self.assertEqual(estimate(pcm, RATE, beats),
                             {"ms": seconds*1000-200, "beat_ms": beats[0], "reason": "video"})

    def test_a_pan_a_mono_song_or_missing_pulse_is_not_a_long_intro(self):
        for options in ({"mono_music": True}, {"wide_seconds": 2}, {"bass": False}, {}):
            pcm, beats = self.scene(**options)
            self.assertNotEqual(estimate(pcm, RATE, beats if options else [])["reason"], "video")

    def test_long_silence_and_an_isolated_pickup_are_distinct(self):
        pcm, beats = self.scene()
        pcm[:87*RATE] = 0
        self.assertEqual(estimate(pcm, RATE, beats)["reason"], "silence")
        pcm[500, 1] = .05
        self.assertEqual(estimate(pcm, RATE, beats)["ms"], 0)

    def test_second_read_is_bounded_and_ordinary_stereo_stays_on_the_short_path(self):
        from unittest.mock import patch
        from musical_opening import recorded_opening

        pcm, beats = self.scene()
        with patch("musical_opening.read_stereo", side_effect=[pcm[:48*RATE], pcm]) as read:
            self.assertEqual(recorded_opening("fixture", RATE, beats)["ms"], 86800)
            self.assertEqual([args[2] for args, _ in read.call_args_list], [48, 174])
        stereo = np.random.default_rng(8).normal(0, .04, (48*RATE, 2))
        with patch("musical_opening.read_stereo", return_value=stereo) as read:
            self.assertEqual(recorded_opening("fixture", RATE, beats)["ms"], 0)
            read.assert_called_once_with("fixture", RATE, 48)

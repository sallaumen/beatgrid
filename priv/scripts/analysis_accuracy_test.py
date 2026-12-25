"""Deterministic signal probes in source time. Run with python priv/scripts/analysis_accuracy_test.py."""
import os
import shutil
import tempfile
import unittest
import wave

import numpy as np

import marker_analyze as markers
from analyze import analyze, tempo_and_beats
from analyze_test import band

RATE = 22050


def pulses(*sections, start=1.37):
    """Seeded broadband transients at independently specified sample positions."""
    at = start
    expected = []
    for count, bpm in sections:
        expected.extend(at + np.arange(count) * 60 / bpm)
        at += count * 60 / bpm
    signal = np.zeros(round((at + 1) * RATE), dtype=np.float32)
    rng = np.random.default_rng(731)
    envelope = np.exp(-np.arange(round(.22 * RATE)) / (.06 * RATE))
    for onset in expected:
        i = round(onset * RATE)
        signal[i:i + len(envelope)] = rng.uniform(-.5, .5, len(envelope)) * envelope
    return signal, np.asarray(expected)


def grids(signal):
    yield "analysis", tempo_and_beats(signal, RATE)
    yield "markers", markers.beat_grid(signal[::2])[:2]


class AnalysisAccuracyTest(unittest.TestCase):
    def check_grid(self, label, detected, expected):
        # Targets are farther apart than 70 ms. Each can credit at most one hit.
        self.assertGreater(len(detected), 0)
        self.assertTrue(np.all(np.diff(detected) > 0))
        distances = np.abs(detected[:, None] - expected[None, :]) * 1000
        errors = distances.min(axis=0)
        hits = np.count_nonzero(errors <= 35)
        precision, recall = hits / len(detected), hits / len(expected)
        print(f"{label}: {hits}/{len(expected)} hits, p95={np.percentile(errors, 95):.1f} ms, "
              f"precision={precision:.1%}, recall={recall:.1%} at 35 ms")
        self.assertGreaterEqual(min(precision, recall), .95)

    def test_variable_lead_in_and_background_with_the_longer_section_first(self):
        rng = np.random.default_rng(1812)
        cases = [((42, bpm),) for bpm in (78.5, 87, 102.4, 110.7, 135.5, 154.6, 170)]
        cases += [((52, a), (36, b)) for a, b in [(87, 111), (124, 96), (110, 135), (135, 110)]]
        for sections in cases:
            start = rng.uniform(.45, 2.3)
            signal, expected = pulses(*sections, start=start)
            signal = signal * rng.uniform(.1, .8) + rng.uniform(-.00003, .00003, len(signal))
            for name, (tempo, beats) in grids(signal):
                with self.subTest(grid=name, sections=sections):
                    cue = markers.intro_cue(signal[::2], beats)
                    self.assertIsNotNone(cue)
                    delta = cue - start * 1000
                    print(f"{name} {sections}: BPM={tempo:.2f}, entry error={delta:+.1f} ms")
                    self.assertLessEqual(abs(delta), 35)
                    self.assertAlmostEqual(tempo, sections[0][1], delta=.6)
                    self.check_grid(name, beats, expected)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires ffmpeg and ffprobe")
    def test_one_wav_through_track_segment_and_marker_decoders(self):
        from segment_analyze import analyze_window

        for bpm in (74, 93.96, 117, 148, 150):
            with self.subTest(bpm=bpm), tempfile.TemporaryDirectory() as folder:
                path = os.path.join(folder, "- Ação [2] d'água.wav")
                signal = np.clip(band(bpm, 40), -1, 1)
                with wave.open(path, "wb") as out:
                    out.setparams((1, 2, RATE, 0, "NONE", ""))
                    out.writeframes((signal * 32000).astype("<i2").tobytes())

                track = analyze(path)
                segment_bpm, key, mode = analyze_window(path, 0, 40_000)
                marker_bpm, _, _ = markers.beat_grid(markers.decode(path))
                print(f"WAV {bpm}: track={track['bpm']}, segment={segment_bpm}, markers={marker_bpm}")
                for value in (track["bpm"], segment_bpm, marker_bpm):
                    self.assertIsNotNone(value)
                    self.assertAlmostEqual(value, bpm, delta=.6)
                self.assertEqual((track["key"], track["mode"], key, mode), (None,) * 4)

    def test_grid_follows_a_change_of_rate(self):
        for first, second in [(96, 128), (128, 96), (89, 144), (100, 114)]:
            signal, expected = pulses((40, first), (48, second))
            for name, (tempo, beats) in grids(signal):
                with self.subTest(grid=name, before=first, after=second):
                    split = np.searchsorted(beats, expected[40] - .15)
                    self.check_grid(f"{name} {first}", beats[:split], expected[:40])
                    self.check_grid(f"{name} {second}", beats[split:], expected[40:])
                    print(f"dominant rate: {second}, measured={tempo:.2f}")
                    self.assertAlmostEqual(tempo, second, delta=.5)

    def test_secondary_transients_do_not_halve_a_fast_rate_or_double_a_slow_one(self):
        for bpm in (74, 147, 148, 168):
            signal = band(bpm, 45)
            for name, (tempo, beats) in grids(signal):
                with self.subTest(grid=name, bpm=bpm):
                    print(f"{name} with subdivisions: {bpm}, measured={tempo:.2f}")
                    self.assertAlmostEqual(tempo, bpm, delta=.6)

    def test_steady_rates_between_the_coarse_tempo_steps(self):
        for bpm in (93.96, 117, 150):
            signal, expected = pulses((40, bpm))
            for name, (tempo, beats) in grids(signal):
                with self.subTest(grid=name, bpm=bpm):
                    print(f"{name}: {bpm} BPM, error={tempo - bpm:+.2f}")
                    self.assertAlmostEqual(tempo, bpm, delta=.25)
                    self.check_grid(name, beats, expected)

    def test_one_bit_of_background_noise_does_not_restore_beats_in_a_break(self):
        signal, expected = pulses((60, 117))
        begin, end = [round(expected[i] * RATE) for i in (24, 36)]
        signal[begin:end] = np.random.default_rng(731).choice([-1, 1], end - begin) / 32768
        for name, (tempo, beats) in grids(signal):
            with self.subTest(grid=name):
                self.assertAlmostEqual(tempo, 117, delta=.25)
                self.assertFalse(np.any((beats > expected[24] - .1) & (beats < expected[36] - .1)))
                self.check_grid(name, beats, np.delete(expected, np.s_[24:36]))

    def test_a_quiet_recording_keeps_its_measured_beats(self):
        signal, expected = pulses((60, 117))
        for name, (tempo, beats) in grids(signal * .01):
            with self.subTest(grid=name):
                self.assertAlmostEqual(tempo, 117, delta=.25)
                self.check_grid(name, beats, expected)

    def test_snap_keeps_the_attack_that_leads_into_the_first_beat(self):
        signal, expected = pulses((20, 120), start=1.07)
        rng = np.random.default_rng(112)
        pickup = slice(RATE, round(1.07 * RATE))
        signal[pickup] = rng.normal(0, .03, len(signal[pickup]))
        mono = signal[::2]
        cue = markers.intro_cue(mono, expected)
        print(f"pickup: cue={cue} ms, error={cue - 1000:+} ms")
        self.assertLessEqual(cue, 1035)
        self.assertGreaterEqual(cue, 875)

    def test_an_internal_silent_break_is_not_filled_with_invented_beats(self):
        signal, expected = pulses((60, 117))
        begin = round(expected[24] * RATE)
        end = round(expected[36] * RATE)
        signal[begin:end] = 0
        for name, (tempo, beats) in grids(signal):
            with self.subTest(grid=name):
                self.assertAlmostEqual(tempo, 117, delta=.25)
                self.assertFalse(np.any((beats > expected[24] - .1) & (beats < expected[36] - .1)))
                self.check_grid(name, beats, np.delete(expected, np.s_[24:36]))

    def test_a_broken_opening_keeps_the_first_sustained_sound(self):
        signal, _ = pulses((40, 117), start=5.25)
        samples = np.arange(RATE // 2)
        signal[RATE:RATE + len(samples)] = .2 * np.sin(2 * np.pi * 440 * samples / RATE)
        mono = signal[::2]
        _, beats, _ = markers.beat_grid(mono)
        cue = markers.intro_cue(mono, beats)
        print(f"broken opening: cue={cue} ms, error={cue - 1000:+} ms")
        self.assertLessEqual(cue, 1035)
        self.assertGreaterEqual(cue, 875)

    def test_unpitched_percussion_has_no_key(self):
        from unittest.mock import patch

        for label, signal in [("noise", np.random.default_rng(42).uniform(-.4, .4, 12 * RATE)),
                              ("pulses", pulses((22, 117))[0]), ("subdivisions", band(148, 12))]:
            with self.subTest(signal=label), patch("librosa.load", return_value=(signal, RATE)):
                measured = analyze("signal.wav")
                self.assertEqual((measured["key"], measured["mode"]), (None, None))
                if label != "noise":
                    self.assertIsNotNone(measured["bpm"])

    def test_set_segments_keep_the_same_measured_tempo_as_the_track(self):
        import segment_analyze
        from unittest.mock import patch

        for bpm in (93.96, 117, 148, 150):
            with self.subTest(bpm=bpm):
                audio = band(bpm, 32)
                with patch.object(segment_analyze, "decode_window", return_value=audio):
                    measured, key, mode = segment_analyze.analyze_window("source.wav", 0, 50_000)
                self.assertEqual((key, mode), (None, None))
                print(f"segment: expected {bpm}, measured {measured}")
                self.assertAlmostEqual(measured, bpm, delta=.6)

    def test_all_major_and_minor_classes_survive_quiet_levels_and_percussion(self):
        import pitch_class

        t = np.arange(4 * RATE) / RATE
        noise = pulses((10, 117))[0][:len(t)]
        for mode in (0, 1):
            for key in range(12):
                with self.subTest(key=key, mode=mode):
                    frequencies = [220 * 2**((key - 9 + step) / 12) for step in (0, 3 + mode, 7)]
                    chord = sum(.15 * np.sin(2 * np.pi * f * t) for f in frequencies)
                    signal = (chord + noise * .25) * .01
                    self.assertEqual(pitch_class.measure(signal, RATE), (key, mode))

    def test_isolated_major_and_minor_triads(self):
        for root, mode, frequencies in [(0, 1, (261.626, 329.628, 391.995)),
                                        (9, 0, (220.0, 261.626, 329.628))]:
            with self.subTest(key=root, mode=mode), tempfile.TemporaryDirectory() as folder:
                path = os.path.join(folder, "- São João [1].wav")
                time = np.arange(5 * RATE) / RATE
                chord = sum(.2 * np.sin(2 * np.pi * f * time) for f in frequencies)
                with wave.open(path, "wb") as out:
                    out.setparams((1, 2, RATE, 0, "NONE", ""))
                    out.writeframes((chord * 32000).astype("<i2").tobytes())
                found = analyze(path)
                print(f"triad: expected {(root, mode)}, found {(found['key'], found['mode'])}")
                self.assertEqual((found["key"], found["mode"]), (root, mode))
                self.assertIsNone(found["bpm"])
                self.assertEqual(found["beats"], [])


if __name__ == "__main__":
    unittest.main()

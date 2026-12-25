"""Only synthetic files. A sparse listening sheet cannot establish full-track precision."""
import hashlib
import json
from pathlib import Path
import shutil
import tempfile
import unittest
import wave

import compare_marks as check


class ListeningTest(unittest.TestCase):
    def setUp(self):
        space = tempfile.TemporaryDirectory()
        self.addCleanup(space.cleanup)
        self.audio = Path(space.name, "ação 1.wav")
        self.audio.write_bytes(b"fixture")
        self.sheet = {"version": 1, "sha256": hashlib.sha256(b"fixture").hexdigest(),
                      "duration_ms": 5000, "beats_ms": [1000, 1500, 2000],
                      "intro_ms": 0, "bpm": 120, "key": 0, "mode": 0}

    def test_sparse_marks_keep_direction_boundaries_zero_and_unavailable_estimates(self):
        marks = check.validate(self.sheet, self.audio)
        track = {"beats": [500, 965, 1535, 2036, 2700], "bpm": 60, "key": 0, "mode": 1}
        marker = {"beats": [], "bpm": None, "intro_ms": 17}
        report = check.compare(marks, track, marker)
        self.assertEqual(report["track"]["offsets_ms"], [-35, 35, 36])
        self.assertEqual(report["track"]["hits"], 2)
        self.assertEqual(report["track"]["bpm_error"], -60)
        self.assertFalse(report["key_matches"])
        self.assertEqual(report["intro_error_ms"], 17)
        self.assertEqual(report["markers"]["offsets_ms"], [None] * 3)
        self.assertIsNone(report["markers"]["bpm_error"])

    def test_mismatched_audio_and_invalid_marks_are_rejected(self):
        for invalid in [{"sha256": "0" * 64}, {"version": 2}, {"duration_ms": 0},
                        {"beats_ms": [300, 200]}, {"beats_ms": [100, 101]},
                        {"beats_ms": [True]}, {"beats_ms": [5000]}, {"intro_ms": -1},
                        {"bpm": float("nan")}, {"key": 12}, {"mode": None},
                        dict.fromkeys(("key", "mode", "bpm", "intro_ms"), None) | {"beats_ms": []}]:
            with self.subTest(change=invalid), self.assertRaises(ValueError):
                check.validate(self.sheet | invalid, self.audio)

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires ffmpeg")
    def test_real_analyzers_match_an_explicit_recording_without_exporting_its_identity(self):
        from analysis_accuracy_test import RATE, pulses
        y, _ = pulses((40, 120), start=1)
        with wave.open(str(self.audio), "wb") as wav:
            wav.setparams((1, 2, RATE, 0, "NONE", ""))
            wav.writeframes((y * 32767).astype("<i2").tobytes())
        self.sheet.update(sha256=hashlib.sha256(self.audio.read_bytes()).hexdigest(),
                          duration_ms=round(len(y) * 1000 / RATE), beats_ms=[1000, 1500, 2000],
                          intro_ms=1000, key=None, mode=None)
        report = check.evaluate(self.audio, self.sheet)
        for grid in ("markers", "track"):
            self.assertEqual(report[grid]["hits"], 3)
            self.assertLess(abs(report[grid]["bpm_error"]), .3)
        self.assertLessEqual(abs(report["intro_error_ms"]), 125)
        self.assertIsNone(report["key_matches"])
        self.assertNotIn(self.audio.name, json.dumps(report, ensure_ascii=False))
        self.assertNotIn(self.sheet["sha256"], json.dumps(report))

    def test_private_readable_report_and_a_rejected_wrong_file(self):
        marks = check.validate(self.sheet, self.audio)
        track = {"beats": [965, 1535, 2036], "bpm": 120.25, "key": 0, "mode": 0}
        marker = {"beats": [], "bpm": None, "intro_ms": None}
        text = check.describe(check.compare(marks, track, marker), marks)
        self.assertIn("2/3", text)
        self.assertIn("+0,25 BPM", text)
        self.assertIn("Dó menor", text)
        self.assertIn("sem estimativa", text)
        self.assertIn("-35", text)
        self.assertNotIn(self.sheet["sha256"], text)
        self.assertNotIn(self.audio.name, text)

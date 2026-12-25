"""Decoder failures must never be reported as a finished musical analysis."""
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import segment_analyze as segment


class DecodeTest(unittest.TestCase):
    def setUp(self):
        tools = tempfile.TemporaryDirectory()
        self.addCleanup(tools.cleanup)
        self.bin = Path(tools.name)
        self.fake("ffprobe", "echo 30.000")
        self.fake("ffmpeg", "exit 0")
        self.path = "-Ação [1] d'água.wav"
        env = patch.dict("os.environ", {"PATH": str(self.bin)})
        env.start()
        self.addCleanup(env.stop)

    def fake(self, name, script):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + script + "\n")
        path.chmod(0o700)

    def test_empty_decoder_is_not_a_short_or_silent_track(self):
        output = []
        with patch.object(segment, "emit", output.append):
            with self.assertRaises(RuntimeError):
                segment.run_segment(self.path, [0])
        self.assertFalse(any("segments" in row for row in output))

    def test_coarse_pass_requires_audio(self):
        with self.assertRaises(RuntimeError):
            segment.coarse_features(self.path, 30000)

    def test_probe_passes_an_option_like_filename_as_input(self):
        self.fake("ffprobe", """previous=
for item; do
  if [ "$previous" = -i ] && [ "$item" = "-Ação [1] d'água.wav" ]; then
    echo 30.000
    exit 0
  fi
  previous=$item
done
exit 2""")
        self.assertEqual(30000, segment.duration_ms(self.path))

    def test_ffmpeg_reports_corruption_instead_of_returning_a_partial_result(self):
        self.fake("ffmpeg", """for item; do
  if [ "$item" = -xerror ]; then exit 1; fi
done
printf '\\000\\000\\000\\000'""")
        with self.assertRaises(subprocess.CalledProcessError):
            segment.decode_window(self.path, 0, 1000, 8000)
        with self.assertRaises(RuntimeError):
            segment.coarse_features(self.path, 1000)

    def test_short_segments_can_still_skip_decoding(self):
        self.assertEqual((None, None, None), segment.analyze_window(self.path, 0, 500))

    def test_empty_audio_is_also_an_error_for_every_marker_pass(self):
        import marker_analyze
        import musical_opening
        import musical_ending

        self.fake("ffprobe", """echo '{"streams":[{"sample_rate":"8000","channels":2}]}'""")
        for fn, args in [
            (marker_analyze.decode, (self.path,)),
            (musical_opening.read_stereo, (self.path, 8000, 2)),
            (musical_ending.recorded_mix_out, (self.path, 30000, [1000], 0)),
        ]:
            with self.subTest(fn=fn.__name__), self.assertRaises(RuntimeError):
                fn(*args)

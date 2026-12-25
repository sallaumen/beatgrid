"""Decoder failures must never be reported as a finished musical analysis."""
from pathlib import Path
import shutil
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

    def test_a_bad_frame_does_not_discard_the_remaining_audio(self):
        # A decoder with -xerror exits on the first damaged frame, even if
        # subsequent frames are readable or only the trailing tags are bad.
        samples = self.bin / "valid.pcm"
        samples.write_bytes(bytes(19 * 8000 * 4))
        self.fake("ffmpeg", f"""for item; do
  if [ "$item" = -xerror ]; then exit 1; fi
done
/bin/cat "{samples}" """)
        self.assertEqual(19 * 8000, len(segment.decode_window(self.path, 0, 20_000, 8000)))

    def test_a_zero_exit_cannot_hide_a_truncated_recording(self):
        import marker_analyze

        samples = self.bin / "cut.pcm"
        samples.write_bytes(bytes(4000 * 4))
        self.fake("ffmpeg", f'/bin/cat "{samples}"')
        for fn, args in [
            (segment.decode_window, (self.path, 0, 1000, 8000)),
            (segment.coarse_features, (self.path, 30_000)),
            (marker_analyze.decode, (self.path,)),
        ]:
            with self.subTest(fn=fn.__name__), self.assertRaises(RuntimeError):
                fn(*args)

    def test_nonzero_decodes_remain_failures(self):
        self.fake("ffmpeg", "exit 1")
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


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "requires ffmpeg and ffprobe")
class DamagedRecordingTest(unittest.TestCase):
    def test_estimated_mp3_duration_is_not_evidence_of_missing_audio(self):
        import marker_analyze

        # Two bit rates and no Xing header. The first seconds do not
        # represent the average bit rate of the rest of this recording.
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "variable.mp3"
            with path.open("wb") as target:
                for rate in ("64k", "192k"):
                    subprocess.run(
                        ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                         "anullsrc=r=44100:cl=mono", "-t", "10", "-b:a", rate,
                         "-write_xing", "0", "-id3v2_version", "0", "-f", "mp3", "-"],
                        stdout=target, check=True,
                    )
            self.assertAlmostEqual(len(marker_analyze.decode(str(path))) / marker_analyze.SR, 20, delta=.2)
            self.assertAlmostEqual(segment.duration_ms(str(path)), 20_000, delta=200)

    def test_longer_video_does_not_extend_the_audio_timeline(self):
        import marker_analyze

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "longer.mp4"
            subprocess.run(
                ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                 "anullsrc=r=44100:cl=mono:d=3", "-f", "lavfi", "-i",
                 "color=size=32x32:rate=2:duration=6", "-c:v", "mpeg4", str(path)],
                check=True, capture_output=True,
            )
            self.assertAlmostEqual(len(marker_analyze.decode(str(path))) / marker_analyze.SR, 3, delta=.1)
            self.assertAlmostEqual(segment.duration_ms(str(path)), 3000, delta=100)

    def test_bad_trailing_data_does_not_mask_a_truncated_mp3(self):
        import marker_analyze

        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Silêncio [1].mp3"
            subprocess.run(
                ["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                 "anullsrc=r=44100:cl=mono", "-t", "20", "-b:a", "128k", str(path)],
                check=True, capture_output=True,
            )
            data = path.read_bytes()
            duration = segment.duration_ms(str(path))
            for label, payload in [
                ("clean", data),
                ("trailing junk", data + b"X" * 4096),
                ("bad frames", data[:152000] + bytes(3072) + data[155072:]),
            ]:
                with self.subTest(case=label):
                    path.write_bytes(payload)
                    self.assertGreater(len(marker_analyze.decode(str(path))), 18 * marker_analyze.SR)
                    self.assertGreater(len(segment.decode_window(str(path), 0, duration, 8000)), 18 * 8000)

            # This stream retains a header declaring the original duration.
            path.write_bytes(data[:len(data) // 2])
            with self.assertRaises(RuntimeError):
                marker_analyze.decode(str(path), duration)
            with self.assertRaises(RuntimeError):
                segment.decode_window(str(path), 0, duration, 8000)

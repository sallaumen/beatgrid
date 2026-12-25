"""Common ffmpeg contract for the analysis scripts."""

import subprocess

import numpy as np


def duration_ms(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=nokey=1:noprint_wrappers=1", "-i", path],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    duration = int(float(out) * 1000)
    if duration <= 0:
        raise ValueError("audio has no measurable duration")
    return duration


def decode_command(path, *, seek=(), output=()):
    # Without -xerror a damaged input can produce a short buffer and exit zero.
    return ["ffmpeg", "-v", "error", "-nostdin", "-xerror", *seek, "-i", path,
            "-map", "0:a:0", *output, "-f", "f32le", "-c:a", "pcm_f32le", "-"]


def samples(data, channels=1):
    if not data or len(data) % (4 * channels):
        raise RuntimeError("ffmpeg returned empty or incomplete PCM")
    values = np.frombuffer(data, dtype="<f4")
    if not np.isfinite(values).all():
        raise RuntimeError("ffmpeg returned non-finite PCM")
    return values if channels == 1 else values.reshape(-1, channels)


def decode_pcm(path, *, channels=1, seek=(), output=()):
    cmd = decode_command(path, seek=seek, output=output)
    data = subprocess.run(cmd, capture_output=True, check=True).stdout
    return samples(data, channels)

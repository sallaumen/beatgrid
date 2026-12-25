"""Common ffmpeg contract for the analysis scripts."""

import subprocess

import numpy as np


def duration_ms(path, *, decoded_ms=None):
    """Use the selected audio stream, never the length of a longer video."""
    probe = subprocess.run(
        ["ffprobe", "-v", "warning", "-select_streams", "a:0",
         "-show_entries", "stream=duration", "-of", "default=nokey=1:noprint_wrappers=1",
         "-i", path],
        capture_output=True, text=True, errors="replace", check=True,
    )
    value = probe.stdout.strip()
    if value in ("", "N/A") or "Estimating duration from bitrate" in probe.stderr:
        # No independent length to check. Do not reject VBR files without
        # an index, or use an estimate to put a cut beyond the last sample.
        return decoded_ms if decoded_ms is not None else _count_duration(path)
    duration = int(float(value) * 1000)
    if duration <= 0:
        raise ValueError("audio has no measurable duration")
    return duration


def _count_duration(path):
    """Bound memory even for an unindexed, hours-long set."""
    rate = 8000
    count = 0
    cmd = decode_command(path, output=["-ac", "1", "-ar", str(rate)])
    with subprocess.Popen(cmd, stdout=subprocess.PIPE) as proc:
        while chunk := proc.stdout.read(65536):
            count += len(chunk)
    if proc.returncode or not count or count % 4:
        raise RuntimeError("cannot measure decoded audio")
    return round(count * 1000 / (4 * rate))


def check_duration(count, rate, expected_ms):
    """Allow encoder delay and isolated bad frames, but not a missing passage."""
    actual_ms = count * 1000 / rate
    tolerance = min(5000, max(250, expected_ms * .075))
    if count == 0 or actual_ms + tolerance < expected_ms:
        raise RuntimeError(f"short decode: {actual_ms:.0f} ms of {expected_ms} ms")


def decode_command(path, *, seek=(), output=()):
    # A bad frame or trailing tags must not discard hours of usable audio.
    # Check the decoded sample count instead of aborting at the first error.
    return ["ffmpeg", "-v", "error", "-nostdin", *seek, "-i", path,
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

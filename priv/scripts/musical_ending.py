"""Find a playable mix-out beat after a sustained fall in the unmixed recording."""
import json
import math
import statistics
import subprocess


BLOCK_MS = 250


def mix_out(levels, peaks, start_ms, duration_ms, beats_ms, intro_ms=0):
    """All levels are dBFS, taking the louder channel in each quarter second."""
    for beat in beats_ms:
        if beat < max(intro_ms + 1, duration_ms - 8000) or beat > duration_ms - 3000:
            continue
        block = (beat - start_ms) // BLOCK_MS
        if block < 28 or block + 4 >= len(levels):
            continue
        # Compare the last six seconds of playing with the three blocks before
        # this beat and *every* block after it, including the final accent.
        reference = statistics.median(levels[block-27:block-3])
        reference_peak = statistics.median(peaks[block-27:block-3])
        tail = levels[block-3:]
        drop = reference - max(tail)
        if drop < 6 or max(peaks[block-3:]) > reference_peak - 3:
            continue
        # There must be music left to blend, and it must continue to decay.
        at_cue = max(levels[block:block+4])
        if at_cue < -50 or at_cue - max(levels[-4:]) < 3:
            continue
        # Only a fade is mixed over: while the record is audible, each second is
        # at least 1 dB below the one before. A held last chord, a soft closing
        # phrase and a fade the file cuts short keep their ending.
        after = levels[block:]
        seconds = [max(after[i:i+4]) for i in range(len(after)-3)]
        if any(now > -50 and now > before - 1 for before, now in zip(seconds, seconds[4:])):
            continue
        # Ignore gaps between individual hits. Protect a quiet coda that returns
        # after a full second's lull, even if it stays below the earlier verse.
        floor = math.inf
        for i in range(4, len(tail)+1):
            level = max(tail[i-4:i])
            if level > -50 and level - floor > 6:
                break
            floor = min(floor, level)
        else:
            return int(beat), round(drop, 1)
    return None, None


def recorded_mix_out(path, duration_ms, beats_ms, intro_ms):
    """Decode the last 18 seconds in the original channels, before DJ gain or EQ."""
    if not beats_ms:
        return None, None

    import numpy as np

    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
         "stream=sample_rate,channels", "-of", "json", path], capture_output=True, check=True)
    stream = json.loads(probe.stdout)["streams"][0]
    rate, channels = int(stream["sample_rate"]), int(stream["channels"])
    start_ms = max(0, (duration_ms // 1000 - 18) * 1000)
    decode = subprocess.run(
        ["ffmpeg", "-v", "error", "-nostdin", "-ss", str(start_ms / 1000), "-i", path,
         "-map", "0:a:0", "-f", "f32le", "-c:a", "pcm_f32le", "-"], capture_output=True, check=True)
    pcm = np.frombuffer(decode.stdout, dtype="<f4").reshape(-1, channels)
    if abs(start_ms + len(pcm) * 1000 / rate - duration_ms) > BLOCK_MS:
        return None, None
    levels, peaks = [], []
    for block in range(math.ceil(len(pcm) * 1000 / (BLOCK_MS * rate))):
        audio = pcm[block*rate//4:(block+1)*rate//4]
        rms = math.sqrt(float(np.mean(audio ** 2, axis=0).max()))
        levels.append(20 * math.log10(max(rms, 1e-8)))
        peaks.append(20 * math.log10(max(float(np.abs(audio).max()), 1e-8)))
    return mix_out(levels, peaks, start_ms, duration_ms, beats_ms, intro_ms or 0)

#!/usr/bin/env python3
"""Detect DJ cue markers for ONE track: entry point, mix-out point, beat grid,
repeated arrangement launches.

  intro_ms  first audible opening on the beat grid.
  outro_ms  a tracked beat inside a steady fade in the closing bars. No early
            exit is suggested for a full-level ending, a held chord, a soft
            closing phrase or a late reprise.
  outro_drop_db  smallest measured RMS drop across the closing stretch.
  repeats   matched entrances into recurring beat-synchronous timbre/harmony.
            These identify an arrangement repeat; its vocal role is unknown.
  sections  first source positions of the retained repeats.

The beat and arrangement analysis decodes to low-rate mono. The closing
levels use the original channels. Without tracked beats, no mix-out is marked.

Usage: marker_analyze.py <audio_path>

stdout (one JSON object per line):
  {"progress": {"stage": str, "done": int, "total": int}}      # zero or more
  {"markers": {"intro_ms": int|null, "outro_ms": int|null,
               "beat_ms": int|null, "bpm": float|null,
               "sections": [int, ...], "repeats": [{"ms": int, "repeat_ms": int}, ...]}}                          # final
"""
import sys
import json
import subprocess
import numpy as np
import librosa

from musical_opening import recorded_opening
from musical_ending import recorded_mix_out

SR = 11025            # mono analysis rate — plenty for energy/beat/structure
HOP = 512             # RMS/feature hop
PHRASE_BEATS = 16     # compare multi-bar passages on the estimated beat grid
SOUND_DB = -50.0      # "there is music here" bound, dBFS-ish on mono RMS


def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def progress(stage, done, total):
    emit({"progress": {"stage": stage, "done": done, "total": total}})


def duration_ms(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "default=nokey=1:noprint_wrappers=1", path],
        capture_output=True, text=True, check=True,
    ).stdout.strip()
    return int(float(out) * 1000)


def decode(path):
    """Decode the whole file to mono float32 at SR via ffmpeg."""
    cmd = ["ffmpeg", "-v", "error", "-nostdin", "-i", path,
           "-ac", "1", "-ar", str(SR), "-f", "f32le", "-"]
    raw = subprocess.run(cmd, capture_output=True, check=True).stdout
    return np.frombuffer(raw, dtype=np.float32)


def beat_grid(y):
    """(bpm, beat times in seconds, beat frames). Empty when unbeatable."""
    try:
        tempo, beats = librosa.beat.beat_track(y=y, sr=SR, hop_length=HOP)
    except Exception:
        return None, np.array([]), np.array([], dtype=int)
    bpm = round(float(np.atleast_1d(tempo)[0]), 2) or None
    order = np.sort(beats)
    times = librosa.frames_to_time(order, sr=SR, hop_length=HOP)
    return bpm, times, order


def snap_ms(ms, beat_times):
    """Snap a millisecond position to the nearest beat (no-op without beats)."""
    if ms is None or beat_times.size == 0:
        return ms
    return int(round(float(beat_times[np.argmin(np.abs(beat_times - ms / 1000.0))]) * 1000))


def first_sustained(mask, hold):
    run = 0
    for i, v in enumerate(mask):
        run = run + 1 if v else 0
        if run >= hold:
            return i - run + 1
    return None


def rms_envelope(y):
    rms = librosa.feature.rms(y=y, hop_length=HOP)[0]
    times = librosa.frames_to_time(np.arange(rms.size), sr=SR, hop_length=HOP)
    return rms, times


def sound_bounds(rms, times):
    """First/last audible frame (> SOUND_DB for ~0.25 s) — the silence trim."""
    if rms.size == 0:
        return None, None
    db = librosa.amplitude_to_db(rms, ref=1.0)
    above = db > SOUND_DB
    hold = max(1, int(0.25 * SR / HOP))
    first = first_sustained(above, hold)
    last_rev = first_sustained(above[::-1], hold)
    first_ms = None if first is None else int(times[first] * 1000)
    last_ms = None if last_rev is None else int(times[rms.size - 1 - last_rev] * 1000)
    return first_ms, last_ms


def beat_features(y, beat_frames):
    """One timbre/harmony column per interval beginning at the corresponding beat."""
    if beat_frames.size < 3 * PHRASE_BEATS:
        return np.empty((0, 0))
    mfcc = librosa.feature.mfcc(y=y, sr=SR, n_mfcc=13, hop_length=HOP)
    chroma = librosa.feature.chroma_stft(y=y, sr=SR, hop_length=HOP)
    feat = np.vstack([librosa.util.normalize(block, norm=2, axis=0) for block in (mfcc, chroma)])
    # Padding adds a column BEFORE the first tracked beat and shifts every cue.
    return librosa.util.sync(feat, beat_frames, pad=False)


def repeated_sections(features, beat_times):
    """Find two entrances into the same sustained passage from different lead-ins.

    Along a self-similarity diagonal the lag is constant. Require the first
    bar AND the following bars to match, with a clear rise from the previous
    bar. This locates the change into the repeat, including quieter pickups.
    A steady vamp, a single accent and a loud change alone have no such edge.
    """
    beats = features.shape[1]
    phrase = PHRASE_BEATS
    bar = 4
    if beats < 3 * phrase or beats > 3000:
        return []
    centered = features - features.mean(axis=1, keepdims=True)
    centered /= np.maximum(features.std(axis=1, keepdims=True), 1e-5)
    normalized = librosa.util.normalize(centered, norm=2, axis=0)
    scores = normalized.T @ normalized
    candidates = []
    for lag in range(2 * phrase, beats - phrase - bar):
        diagonal = scores.diagonal(lag)
        total = np.concatenate(([0.0], np.cumsum(diagonal, dtype=float)))
        start = np.arange(bar, len(diagonal) - phrase + 1)
        before = (total[start] - total[start - bar]) / bar
        first = (total[start + bar] - total[start]) / bar
        following = (total[start + phrase] - total[start + bar]) / (phrase - bar)
        rise = first - before
        valid = (first >= .62) & (following >= .58) & (rise >= .32)
        for i in np.flatnonzero(valid):
            a = int(start[i])
            score = min(first[i], following[i]) + .45 * rise[i]
            candidates.append((score, a, a + lag))

    # Group entrances supported by more than one rendition. Two later takes
    # often sound closer to one another than either does to the first verse.
    # Each edge still carries the exact pair that passed the acoustic checks.
    centers = {}
    neighbors = {}
    for score, a, b in sorted(candidates, reverse=True):
        pair = []
        for pos in (a, b):
            near = [centers[i] for i in range(pos - 2, pos + 3) if i in centers]
            node = min(near, key=lambda i: abs(i - pos)) if near else pos
            centers[node] = node
            pair.append(node)
        left, right = pair
        neighbors.setdefault(left, {}).setdefault(right, (a, b, score))
        neighbors.setdefault(right, {}).setdefault(left, (a, b, score))

    kept = []
    occupied = set()
    for node, links in sorted(neighbors.items(), key=lambda item: (
            len(item[1]), max(edge[2] for edge in item[1].values())), reverse=True):
        family = {node, *links}
        if any(abs(p - q) < phrase for p in family for q in occupied):
            continue
        # Earliest evidenced rendition; strongest direct partner for that take.
        earliest = min(family)
        edges = [edge for partner, edge in neighbors[earliest].items() if partner in family]
        best = max(score for _, _, score in edges)
        a, b, _ = min((edge for edge in edges if edge[2] >= .9 * best),
                      key=lambda edge: edge[1])
        # The strongest contrast can be a beat or two inside the phrase.
        # Follow an already matching pickup back to its first grid interval.
        for _ in range(bar):
            if a == 0 or scores[a - 1, b - 1] < .45:
                break
            a, b = a - 1, b - 1
        kept.append((a, b))
        occupied.update(family)
        if len(kept) == 3:
            break
    return [{"ms": int(round(beat_times[a] * 1000)),
             "repeat_ms": int(round(beat_times[b] * 1000))} for a, b in sorted(kept)]


def main():
    path = sys.argv[1]
    dur = duration_ms(path)
    progress("decoding", 0, 1)
    y = decode(path)
    progress("decoding", 1, 1)
    bpm, beat_times, beat_frames = beat_grid(y)
    progress("beats", 1, 1)

    rms, times = rms_envelope(y)
    first_sound, _last_sound = sound_bounds(rms, times)
    intro_ms = snap_ms(first_sound, beat_times)

    features = beat_features(y, beat_frames)
    beats_ms = [round(float(t) * 1000) for t in beat_times]
    opening = recorded_opening(path, SR, beats_ms)
    outro_ms, drop_db = recorded_mix_out(path, dur, beats_ms, intro_ms)
    repeats = [r for r in repeated_sections(features, beat_times)
               if r["ms"] >= (intro_ms or 0) + 3000 and r["repeat_ms"] < (outro_ms or dur)]
    secs = [r["ms"] for r in repeats]
    progress("structure", 1, 1)

    beat_ms = None
    if beat_times.size >= 2:
        beat_ms = int(round(float(np.median(np.diff(beat_times))) * 1000))
    emit({"markers": {"opening": opening, "intro_ms": intro_ms, "outro_ms": outro_ms, "outro_drop_db": drop_db,
                      "beat_ms": beat_ms, "bpm": bpm, "sections": secs, "repeats": repeats}})


if __name__ == "__main__":
    main()

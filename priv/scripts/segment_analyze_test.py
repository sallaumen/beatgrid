#!/usr/bin/env python3
"""Self-contained checks for segment_analyze boundary detection (run: python3 this).

No pytest in this repo; this is a plain assert script exercising the pure boundary
logic (novelty peaks + min/max-gap enforcement) on synthetic features.
"""
import os
import sys
import unittest

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import segment_analyze as sa

MIN_GAP = 60_000
MAX_GAP = 420_000


def gaps(bounds):
    b = sorted(bounds)
    return [b[i + 1] - b[i] for i in range(len(b) - 1)]


def test_a_flat_recording_has_no_dj_change_candidates():
    assert sa.novelty_peaks(np.ones((20, 120)), 240_000) == []


def test_a_single_jump_splits_tracks_at_the_center_of_the_smoothed_peak():
    features = np.zeros((20, 120))
    features[0, :60] = 1
    features[1, 60:] = 1
    assert sa.detect_boundaries(features, 240_000) == [120_000]


def test_one_jump_produces_one_candidate_even_after_smoothing():
    features = np.zeros((20, 120))
    features[0, :60] = 1
    features[1, 60:] = 1
    peaks = sa.novelty_peaks(features, 240_000)
    assert [p["start_ms"] for p in peaks] == [120_000], peaks
    assert peaks[0]["strength"] > 0


def test_enforce_max_gap_splits_long_stretch():
    # a single 15-min stretch with no candidate peaks must be split below MAX_GAP
    out = sa.enforce_max_gap([0, 900_000], [], MIN_GAP, MAX_GAP, 900_000)
    assert max(gaps(out)) <= MAX_GAP, f"gap exceeds max: {gaps(out)}"
    print("ok enforce_max_gap_splits_long_stretch", out)


def test_enforce_max_gap_prefers_a_peak():
    # given a strong peak inside the long gap, the split lands on it
    out = sa.enforce_max_gap([0, 600_000], [(500_000, 9.0), (480_000, 1.0)], MIN_GAP, MAX_GAP, 600_000)
    assert 500_000 in out, f"did not split on the strong peak: {out}"
    print("ok enforce_max_gap_prefers_a_peak", out)


def test_detect_boundaries_finds_real_transitions():
    # 360 s of features (2 s/col -> 180 cols): blocks change at 120 s and 240 s
    cols = 180
    feat = np.zeros((20, cols))
    feat[:, :60] = 1.0
    feat[:, 60:120] = -1.0
    alt = np.tile([1.0, -1.0], 10).reshape(-1, 1)
    feat[:, 120:] = alt
    norms = np.linalg.norm(feat, axis=0, keepdims=True)
    norms[norms == 0] = 1.0
    feat = feat / norms

    bounds = sa.detect_boundaries(feat, 360_000)
    assert any(abs(b - 120_000) <= 6_000 for b in bounds), f"no boundary ~120s: {bounds}"
    assert any(abs(b - 240_000) <= 6_000 for b in bounds), f"no boundary ~240s: {bounds}"
    # invariants: no segment longer than MAX_GAP, boundaries spaced >= MIN_GAP
    allb = [0] + sorted(bounds) + [360_000]
    assert max(gaps(allb)) <= MAX_GAP, f"a segment exceeds max: {gaps(allb)}"
    assert min(gaps(sorted(bounds))) >= MIN_GAP if len(bounds) > 1 else True
    print("ok detect_boundaries_finds_real_transitions", bounds)


def test_long_quiet_set_is_still_chopped():
    # featureless 20-min set (no transitions) must NOT come back as one segment
    feat = np.ones((20, 600))  # 1200 s at 2 s/col
    norms = np.linalg.norm(feat, axis=0, keepdims=True)
    feat = feat / norms
    bounds = sa.detect_boundaries(feat, 1_200_000)
    allb = [0] + sorted(bounds) + [1_200_000]
    assert max(gaps(allb)) <= MAX_GAP, f"quiet set left a huge segment: {gaps(allb)}"
    # ...but it must NOT be packed every min_gap — a featureless set has no transitions,
    # so it should only be chopped by the max-gap rule (chunks well above min_gap).
    assert min(gaps(allb)) >= 2 * MIN_GAP, f"quiet set over-segmented: {gaps(allb)}"
    print("ok long_quiet_set_is_still_chopped", bounds)


def analyzed_with(decode, start_ms, end_ms):
    original, sa.decode_window = sa.decode_window, decode
    try:
        return sa.analyze_window("set.mp3", start_ms, end_ms)
    finally:
        sa.decode_window = original


def test_a_silent_stretch_has_no_key():
    found = analyzed_with(lambda _path, _start, ms, sr: np.zeros(ms * sr // 1000, np.float32), 0, 30_000)
    assert found == (None, None, None), f"silence was given a tempo or a key: {found}"
    print("ok a_silent_stretch_has_no_key")


def test_an_hours_long_stretch_is_decoded_in_bounded_memory():
    # a tracklist with only "00:00" leaves the whole 4 h recording as one segment
    asked = []

    def decode(_path, start_ms, ms, sr):
        asked.append((start_ms, ms))
        return np.zeros(sr * 2, np.float32)

    analyzed_with(decode, 0, 4 * 3_600_000)
    assert asked[0][1] <= MAX_GAP, f"decoded {asked[0][1] / 60_000:.0f} min at once"
    assert asked[0][0] + asked[0][1] <= 4 * 3_600_000
    print("ok an_hours_long_stretch_is_decoded_in_bounded_memory", asked)


def load_tests(_loader, tests, _pattern):
    """CI discovers unittest cases only; run the plain functions above there too."""
    tests.addTests(unittest.FunctionTestCase(check) for name, check in sorted(globals().items())
                   if name.startswith("test_"))
    return tests


if __name__ == "__main__":
    test_a_flat_recording_has_no_dj_change_candidates()
    test_one_jump_produces_one_candidate_even_after_smoothing()
    test_a_single_jump_splits_tracks_at_the_center_of_the_smoothed_peak()
    test_enforce_max_gap_splits_long_stretch()
    test_enforce_max_gap_prefers_a_peak()
    test_detect_boundaries_finds_real_transitions()
    test_long_quiet_set_is_still_chopped()
    test_a_silent_stretch_has_no_key()
    test_an_hours_long_stretch_is_decoded_in_bounded_memory()
    print("ALL PASS")

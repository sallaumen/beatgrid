"""The accelerated reduction must preserve the original vocal recurrence."""
import os
import unittest
from unittest.mock import patch

import librosa
import numpy as np
import scipy.sparse

import voice_neighbors as neighbors


def recurrence(columns):
    pointers = np.asarray([0, *np.cumsum([len(c) for c in columns])], dtype=np.int32)
    indices = np.asarray(sum(columns, []), dtype=np.int32)
    data = np.arange(len(indices), dtype=np.float32)
    size = len(columns)
    return scipy.sparse.csc_matrix((data, indices, pointers), shape=(size, size))


def fixtures():
    rng = np.random.default_rng(42)
    return (
        rng.random((17, 90), dtype=np.float32)[:, ::2],
        np.zeros((13, 40), dtype=np.float32),
        np.tile(np.arange(26, dtype=np.float32).reshape(13, 2), (1, 20)),
    )


class VoiceNeighborsTest(unittest.TestCase):
    def test_cpu_reduction_matches_public_reference(self):
        for spectrum in fixtures():
            original = librosa.decompose.nn_filter(spectrum, aggregate=np.median,
                                                    metric="cosine", width=3)
            np.testing.assert_array_equal(
                neighbors.repeated_spectrum(spectrum, width=3, backend="cpu"), original)

    def test_unproven_dependency_versions_use_library_graph(self):
        s = fixtures()[0]
        with patch.object(neighbors, "pruning_verified", return_value=False), \
                patch.object(neighbors, "optimized_graph", side_effect=AssertionError("unverified graph")):
            graph = neighbors.connectivity_graph(s, width=3)
        expected = librosa.segment.recurrence_matrix(s, metric="cosine", width=3, sparse=True)
        np.testing.assert_array_equal(graph.toarray(), expected.toarray())

    def test_missing_metal_uses_same_cpu_graph(self):
        s = fixtures()[0]
        with patch.object(neighbors, "load_metal", return_value=None):
            actual = neighbors.repeated_spectrum(s, width=3)
            with self.assertRaisesRegex(RuntimeError, "Metal"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")
        np.testing.assert_array_equal(actual, neighbors.repeated_spectrum(s, width=3, backend="cpu"))

    def test_runtime_gpu_failure_warns_and_preserves_cpu_result(self):
        s = fixtures()[0]
        with patch.object(neighbors, "load_metal", return_value=object()), \
                patch.object(neighbors, "metal_median", side_effect=RuntimeError("device lost")):
            with self.assertWarnsRegex(RuntimeWarning, "Metal"):
                actual = neighbors.repeated_spectrum(s, width=3)
            with self.assertRaisesRegex(RuntimeError, "device lost"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")
        np.testing.assert_array_equal(actual, neighbors.repeated_spectrum(s, width=3, backend="cpu"))

    def test_float64_never_silently_downcasts_to_gpu(self):
        s = fixtures()[0].astype(np.float64)
        expected = neighbors.repeated_spectrum(s, width=3, backend="cpu")
        with patch.object(neighbors, "load_metal", return_value=object()), \
                patch.object(neighbors, "metal_median", side_effect=AssertionError("downcast")):
            np.testing.assert_array_equal(neighbors.repeated_spectrum(s, width=3), expected)
            with self.assertRaisesRegex(RuntimeError, "incompatible"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")

    def test_unverified_mlx_version_never_initializes_metal(self):
        neighbors.load_metal.cache_clear()
        try:
            with patch.object(neighbors.sys, "platform", "darwin"), \
                    patch.object(neighbors.platform, "machine", return_value="arm64"), \
                    patch.object(neighbors, "package_version", return_value="99.0.0"):
                with self.assertWarnsRegex(RuntimeWarning, "unverified MLX"):
                    self.assertIsNone(neighbors.load_metal())
        finally:
            neighbors.load_metal.cache_clear()

    def test_invalid_backend_is_rejected(self):
        with self.assertRaises(ValueError):
            neighbors.repeated_spectrum(fixtures()[0], width=3, backend="unknown")

    def test_verified_graph_preserves_ties_and_sparse_pointer_order(self):
        if not neighbors.pruning_verified():
            self.skipTest("optimized graph requires the explicitly verified dependency versions")
        for s in fixtures():
            a = librosa.segment.recurrence_matrix(s, metric="cosine", width=3, sparse=True)
            b = neighbors.optimized_graph(s, width=3)
            np.testing.assert_array_equal(a.indptr, b.indptr)
            np.testing.assert_array_equal(a.indices, b.indices)
            np.testing.assert_array_equal(a.data, b.data)


@unittest.skipUnless(os.environ.get("BEATGRID_TEST_METAL") == "1", "native Metal gate is opt-in")
class NativeMetalTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.mx = neighbors.load_metal()
        if cls.mx is None:
            raise RuntimeError("Native Metal gate requested but device unavailable")

    def test_end_to_end_reduction_matches_reference(self):
        for s in fixtures():
            reference = librosa.decompose.nn_filter(s, aggregate=np.median,
                                                    metric="cosine", width=3)
            actual = neighbors.repeated_spectrum(s, width=3, backend="gpu")
            np.testing.assert_array_equal(actual, reference)

    def test_bounded_gather_preserves_sparse_ties_duplicates_and_empty_columns(self):
        graph = recurrence([[], [0], [3, 0], [1, 1, 2], [2, 0, 4, 3]])
        s = np.array([[0, 1, 1, 4, 5], [8, 5, 7, 2, 0], [3, -2, 4, 9, 0]], dtype=np.float32)
        reference = librosa.decompose.nn_filter(s, rec=graph, aggregate=np.median)
        for budget in (32, 256, 4096):
            np.testing.assert_array_equal(neighbors.metal_median(s, graph, self.mx, gather_bytes=budget), reference)


if __name__ == "__main__":
    unittest.main()

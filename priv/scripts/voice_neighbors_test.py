"""The accelerated reduction must preserve the original vocal recurrence."""
import os
import unittest
from unittest.mock import patch
from types import SimpleNamespace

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
    def setUp(self):
        self.addCleanup(patch.stopall)
        patch.object(neighbors, "_GPU_MIN_ELEMENTS", 0).start()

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

    def test_missing_gpu_uses_same_cpu_graph(self):
        s = fixtures()[0]
        with patch.object(neighbors, "load_gpu", return_value=None):
            actual = neighbors.repeated_spectrum(s, width=3)
            with self.assertRaisesRegex(RuntimeError, "GPU"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")
        np.testing.assert_array_equal(actual, neighbors.repeated_spectrum(s, width=3, backend="cpu"))

    def test_runtime_gpu_failure_warns_and_preserves_cpu_result(self):
        s = fixtures()[0]
        with patch.object(neighbors, "load_gpu", return_value=object()), \
                patch.object(neighbors, "gpu_median", side_effect=RuntimeError("device lost")):
            with self.assertWarnsRegex(RuntimeWarning, "GPU"):
                actual = neighbors.repeated_spectrum(s, width=3)
            with self.assertRaisesRegex(RuntimeError, "device lost"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")
        np.testing.assert_array_equal(actual, neighbors.repeated_spectrum(s, width=3, backend="cpu"))

    def test_float64_never_silently_downcasts_to_gpu(self):
        s = fixtures()[0].astype(np.float64)
        expected = neighbors.repeated_spectrum(s, width=3, backend="cpu")
        with patch.object(neighbors, "load_gpu", return_value=object()), \
                patch.object(neighbors, "gpu_median", side_effect=AssertionError("downcast")):
            np.testing.assert_array_equal(neighbors.repeated_spectrum(s, width=3), expected)
            with self.assertRaisesRegex(RuntimeError, "incompatible"):
                neighbors.repeated_spectrum(s, width=3, backend="gpu")

    def test_unrepresentable_values_do_not_initialize_gpu(self):
        for value in (np.nan, np.inf, -1, np.finfo(np.float32).tiny,
                      np.finfo(np.float32).max):
            s = np.ones((2, 40), dtype=np.float32)
            s[0, 0] = value
            graph = recurrence([[1]] * 40)
            with patch.object(neighbors, "connectivity_graph", return_value=graph),                     patch.object(neighbors, "load_gpu", side_effect=AssertionError("GPU initialized")):
                with self.assertRaisesRegex(RuntimeError, "incompatible"):
                    neighbors.repeated_spectrum(s, width=3, backend="gpu")

    def test_degree_limit_uses_same_cpu_contract(self):
        s = np.arange(258, dtype=np.float32).reshape(1, 258)
        graph = recurrence([list(range(257))] + [[]] * 257)
        with patch.object(neighbors, "connectivity_graph", return_value=graph),                 patch.object(neighbors, "load_gpu", side_effect=AssertionError("GPU initialized")):
            actual = neighbors.repeated_spectrum(s, width=3)
        np.testing.assert_array_equal(actual, librosa.decompose.nn_filter(s, rec=graph, aggregate=np.median))

    def test_unverified_wgpu_version_never_initializes_gpu(self):
        neighbors.load_gpu.cache_clear()
        try:
            with patch.object(neighbors.voice_gpu, "package_version", return_value="99.0.0"):
                with self.assertWarnsRegex(RuntimeWarning, "unverified wgpu"):
                    self.assertIsNone(neighbors.load_gpu())
        finally:
            neighbors.load_gpu.cache_clear()

    def test_software_renderer_is_not_gpu(self):
        for kind, backend in [("CPU", "Vulkan"), ("Unknown", "Metal"), ("DiscreteGPU", "OpenGL")]:
            adapter = SimpleNamespace(info={"adapter_type": kind, "backend_type": backend})
            self.assertFalse(neighbors.voice_gpu.hardware_adapter(adapter))
        for kind, backend in [("IntegratedGPU", "Metal"), ("DiscreteGPU", "Vulkan"), ("DiscreteGPU", "D3D12")]:
            adapter = SimpleNamespace(info={"adapter_type": kind, "backend_type": backend})
            self.assertTrue(neighbors.voice_gpu.hardware_adapter(adapter))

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


@unittest.skipUnless(os.environ.get("BEATGRID_TEST_GPU") == "1" or
                     os.environ.get("BEATGRID_TEST_VULKAN_SOFTWARE") == "1", "shader gate is opt-in")
class GPUShaderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.environ.get("BEATGRID_TEST_VULKAN_SOFTWARE") == "1":
            import wgpu
            adapter = wgpu.gpu.request_adapter_sync(force_fallback_adapter=True)
            info = adapter.info
            if info["adapter_type"] != "CPU" or info["backend_type"] != "Vulkan":
                raise RuntimeError(f"Expected software Vulkan adapter, got {info}")
            cls.device = adapter.request_device_sync()
            # Conformance only: production still rejects software adapters.
            patcher = patch.object(neighbors, "load_gpu", return_value=cls.device)
            cls.addClassCleanup(patcher.stop)
            patcher.start()
        else:
            cls.device = neighbors.load_gpu()
            if cls.device is None:
                raise RuntimeError("Physical GPU gate requested but device unavailable")
        print(f"Shader conformance adapter: {cls.device.adapter.info}", flush=True)

    def test_end_to_end_reduction_matches_reference(self):
        for s in fixtures():
            reference = librosa.decompose.nn_filter(s, aggregate=np.median,
                                                    metric="cosine", width=3)
            actual = neighbors.repeated_spectrum(s, width=3, backend="gpu")
            np.testing.assert_array_equal(actual, reference)

    def test_maximum_neighbor_degree_and_varied_tiles(self):
        rng = np.random.default_rng(2026)
        s = rng.random((17, 514), dtype=np.float32)[:, ::2]
        graph = recurrence([list(range(degree)) for degree in [0, 1, 3, 64, 127, 128, 255, 256]] +
                           [[0, 1]] * 249)
        expected = librosa.decompose.nn_filter(s, rec=graph, aggregate=np.median)
        actual = neighbors.gpu_median(s, graph, self.device, tile_bytes=257 * 4 * 3)
        np.testing.assert_array_equal(actual, expected)

    def test_bounded_tiles_preserve_sparse_ties_duplicates_and_empty_columns(self):
        graph = recurrence([[], [0], [3, 0], [1, 1, 2], [2, 0, 4, 3]])
        s = np.array([[0, 1, 1, 4, 5], [8, 5, 7, 2, 0], [3, 2, 4, 9, 0]], dtype=np.float32)
        reference = librosa.decompose.nn_filter(s, rec=graph, aggregate=np.median)
        for budget in (32, 256, 4096):
            np.testing.assert_array_equal(neighbors.gpu_median(s, graph, self.device, tile_bytes=budget), reference)


if __name__ == "__main__":
    unittest.main()

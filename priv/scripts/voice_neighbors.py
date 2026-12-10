"""Bounded REPET-SIM neighbor reduction with an optional portable GPU backend.

The sparse graph remains the single musical contract. The public librosa
graph is used on dependency versions that have not been proven equivalent
to the vectorized pruning implementation. Both reducers consume that same
graph, preserving its ordering, repeated indices and empty-frame behavior.
"""
import warnings

import librosa
import numpy as np
import scipy
import sklearn
from sklearn.neighbors import NearestNeighbors

import voice_gpu
from voice_gpu import load_gpu, gpu_median

# These precise versions were tested against librosa's connectivity graph
# including its argsort tie permutation. Never reinterpret ties as distance.
_GPU_MIN_ELEMENTS = 100_000
_VERIFIED_PRUNING = ("0.11.0", "2.4.6", "1.17.1", "1.9.1")


def pruning_verified():
    return (librosa.__version__, np.__version__, scipy.__version__,
            sklearn.__version__) == _VERIFIED_PRUNING


def optimized_graph(spectrum, *, width):
    """Vectorize the verified librosa connectivity-only pruning step."""
    if spectrum.ndim != 2:
        raise ValueError("expected 2-D spectrogram")
    frames = spectrum.shape[1]
    if width < 1 or width >= (frames - 1) // 2:
        raise ValueError("invalid recurrence width")

    data = spectrum.swapaxes(-1, 0).reshape((frames, -1), order="F")
    k = int(2 * np.ceil(np.sqrt(frames - 2 * width + 1)))
    neighbors = NearestNeighbors(n_neighbors=min(frames - 1, k + 2 * width),
                                 metric="cosine", algorithm="auto")
    neighbors.fit(data)
    rec = neighbors.kneighbors_graph(mode="connectivity")
    # librosa masks the exclusion band and traverses sorted column indices.
    rec.sort_indices()
    rows = np.repeat(np.arange(frames), np.diff(rec.indptr))
    rec.data[np.abs(rows - rec.indices) < width] = 0
    rec.eliminate_zeros()

    counts = np.diff(rec.indptr)
    for degree in np.unique(counts[counts > k]):
        degree = int(degree)
        selected = np.flatnonzero(counts == degree)
        # All surviving weights are one. Match the reference's default
        # NumPy tie permutation, not a nearest-distance top-k.
        drop = np.argsort(np.ones((1, degree), dtype=rec.dtype))[0, k:]
        rec.data[(rec.indptr[selected, None] + drop).ravel()] = 0
    rec.eliminate_zeros()
    return rec.astype(bool).T


def connectivity_graph(spectrum, *, width):
    if pruning_verified() and spectrum.ndim == 2:
        return optimized_graph(spectrum, width=width)
    return librosa.segment.recurrence_matrix(spectrum, metric="cosine",
                                             width=width, sparse=True)


def repeated_spectrum(spectrum, *, width, backend="auto"):
    """Single recurrence contract with a portable CPU reduction and optional hardware GPU."""
    if backend not in ("auto", "cpu", "gpu"):
        raise ValueError("invalid vocal reduction backend")

    graph = connectivity_graph(spectrum, width=width)
    # Tiny spectra do not justify device initialization and transfers. Forced
    # GPU tests still exercise all supported sizes.
    if backend == "gpu" or (backend == "auto" and spectrum.size >= _GPU_MIN_ELEMENTS):
        device = load_gpu() if voice_gpu.compatible(spectrum, graph) else None
        if device is not None:
            try:
                return gpu_median(spectrum, graph, device)
            except (RuntimeError, OSError, MemoryError) as error:
                if backend == "gpu":
                    raise
                warnings.warn(f"GPU vocal reduction failed; using CPU: {error}", RuntimeWarning)
        elif backend == "gpu":
            raise RuntimeError("GPU is unavailable or the spectrum is incompatible")

    return librosa.decompose.nn_filter(spectrum, rec=graph, aggregate=np.median)

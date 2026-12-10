"""Bounded REPET-SIM neighbor reduction with an optional Apple Metal backend.

The sparse graph remains the single musical contract. The public librosa
graph is used on dependency versions that have not been proven equivalent
to the vectorized pruning implementation. Both reducers consume that same
graph, preserving its ordering, repeated indices and empty-frame behavior.
"""
from functools import lru_cache
from importlib.metadata import PackageNotFoundError, version as package_version
import platform
import sys
import warnings

import librosa
import numpy as np
import scipy
import sklearn
from sklearn.neighbors import NearestNeighbors

# These precise versions were tested against librosa's connectivity graph
# including its argsort tie permutation. Never reinterpret ties as distance.
_VERIFIED_PRUNING = ("0.11.0", "2.4.6", "1.17.1", "1.9.1")
_VERIFIED_MLX = "0.32.5"
_GATHER_BYTES = 32 * 1024**2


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


@lru_cache(maxsize=1)
def load_metal():
    """Discover the optional backend without importing MLX on Linux."""
    if sys.platform != "darwin" or platform.machine() != "arm64":
        return None
    try:
        installed = package_version("mlx")
        if installed != _VERIFIED_MLX:
            warnings.warn(f"unverified MLX version {installed}; using CPU", RuntimeWarning)
            return None
        import mlx.core as mx
        return mx if mx.metal.is_available() else None
    except (ImportError, PackageNotFoundError):
        return None
    except (RuntimeError, OSError) as error:
        warnings.warn(f"Metal unavailable for vocal reduction: {error}", RuntimeWarning)
        return None


def _tiles(spectrum, recurrence, gather_bytes):
    """Tile by frequency and neighbor degree to bound each dense gather."""
    frequencies, _ = spectrum.shape
    pointers = recurrence.indptr
    counts = np.diff(pointers)
    for degree in np.unique(counts):
        degree = int(degree)
        if degree == 0 or frequencies == 0:
            continue
        row_bytes = degree * spectrum.dtype.itemsize
        if row_bytes > gather_bytes:
            raise ValueError("gather budget cannot hold one complete neighbor vector")
        frequency_tile = min(frequencies, gather_bytes // row_bytes)
        frame_tile = max(1, gather_bytes // (frequency_tile * row_bytes))
        frames = np.flatnonzero(counts == degree)
        offsets = np.arange(degree)
        for start in range(0, len(frames), frame_tile):
            selected = frames[start:start + frame_tile]
            targets = recurrence.indices[pointers[selected, None] + offsets]
            for first in range(0, frequencies, frequency_tile):
                band = slice(first, min(frequencies, first + frequency_tile))
                yield band, selected, targets


def metal_compatible(spectrum):
    return spectrum.ndim == 2 and spectrum.dtype == np.float32 and np.isfinite(spectrum).all()


def metal_median(spectrum, recurrence, mx, *, gather_bytes=_GATHER_BYTES):
    """Reduce the verified sparse graph; measure completed GPU work, not enqueue."""
    if not metal_compatible(spectrum):
        raise ValueError("Metal vocal reduction requires a finite float32 spectrogram")
    if recurrence.format not in ("csr", "csc") or recurrence.shape != (spectrum.shape[1],) * 2:
        raise ValueError("invalid recurrence graph")
    if not isinstance(gather_bytes, int) or gather_bytes < spectrum.dtype.itemsize:
        raise ValueError("invalid gather budget")

    source = mx.array(np.ascontiguousarray(spectrum))
    result = np.array(spectrum, copy=True, order="K")
    mx.eval(source)
    for band, frames, targets in _tiles(spectrum, recurrence, gather_bytes):
        block = mx.take(source[band], mx.array(targets), axis=1, stream=mx.gpu)
        reduced = mx.median(block, axis=-1, stream=mx.gpu)
        mx.eval(reduced)
        mx.synchronize(mx.gpu)
        result[band, frames] = np.asarray(reduced)
    return result


def repeated_spectrum(spectrum, *, width, backend="auto"):
    """Single recurrence contract with a portable CPU reduction and optional Metal."""
    if backend not in ("auto", "cpu", "gpu"):
        raise ValueError("invalid vocal reduction backend")

    graph = connectivity_graph(spectrum, width=width)
    if backend != "cpu":
        mx = load_metal()
        if mx is not None and metal_compatible(spectrum):
            try:
                return metal_median(spectrum, graph, mx)
            except (RuntimeError, OSError, MemoryError) as error:
                if backend == "gpu":
                    raise
                warnings.warn(f"Metal vocal reduction failed; using CPU: {error}", RuntimeWarning)
        elif backend == "gpu":
            raise RuntimeError("Metal is unavailable or the spectrum is incompatible")

    return librosa.decompose.nn_filter(spectrum, rec=graph, aggregate=np.median)

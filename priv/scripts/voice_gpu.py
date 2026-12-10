"""One bounded WebGPU reducer shared by Metal, Vulkan, and Direct3D devices."""
from functools import lru_cache
from importlib.metadata import PackageNotFoundError, version as package_version
import warnings

import numpy as np

_VERIFIED_WGPU = "0.32.0"
_TILE_BYTES = 16 * 1024**2
_GRAPH_BYTES = 32 * 1024**2
_MAX_DEGREE = 256

# One workgroup reduces a frequency/frame neighbor vector using a bitonic sort.
# Every compare-exchange touches a distinct pair; the barrier separates passes.
# Padding is above all finite values, and empty columns preserve the source.
_SHADER = r"""
@group(0) @binding(0) var<storage,read> source: array<f32>;
@group(0) @binding(1) var<storage,read> pointers: array<u32>;
@group(0) @binding(2) var<storage,read> targets: array<u32>;
@group(0) @binding(3) var<storage,read_write> output: array<f32>;
var<workgroup> values: array<f32,256>;
override slots: u32 = 256u;
@compute @workgroup_size(64)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) lane: u32) {
    let frame = group.x;
    let n = arrayLength(&pointers) - 1u;
    let start = pointers[frame];
    let count = pointers[frame+1u] - start;
    let offset = group.y*n;
    for (var i=lane; i<slots; i+=64u) {
        var v=3.402823466e+38;
        if (i<count) { v=source[offset+targets[start+i]]; }
        values[i]=v;
    }
    workgroupBarrier();
    for (var k=2u; k<=slots; k*=2u) {
        for (var j=k/2u; j>0u; j/=2u) {
            for (var i=lane; i<slots; i+=64u) {
                let b=i^j;
                if (b>i) {
                    let x=values[i]; let y=values[b];
                    if (((i&k)==0u && x>y) || ((i&k)!=0u && x<y)) {
                        values[i]=y; values[b]=x;
                    }
                }
            }
            workgroupBarrier();
        }
    }
    if (lane==0u) {
        var result=source[offset+frame];
        if (count>0u) {
            result=values[count/2u];
            if (count%2u==0u) { result=(result+values[count/2u-1u])*0.5; }
        }
        output[offset+frame]=result;
    }
}
"""

def hardware_adapter(adapter):
    info = adapter.info
    return (info["adapter_type"] in ("IntegratedGPU", "DiscreteGPU") and
            info["backend_type"] in ("Metal", "Vulkan", "D3D12"))


@lru_cache(maxsize=1)
def load_gpu():
    """Do not accidentally accelerate on a software Vulkan/Direct3D adapter."""
    try:
        installed = package_version("wgpu")
        if installed != _VERIFIED_WGPU:
            warnings.warn(f"unverified wgpu version {installed}; using CPU", RuntimeWarning)
            return None
        import wgpu
    except (ImportError, PackageNotFoundError):
        return None
    try:
        adapter = wgpu.gpu.request_adapter_sync(power_preference="high-performance",
                                                force_fallback_adapter=False)
        if not hardware_adapter(adapter):
            return None
        return adapter.request_device_sync()
    except (RuntimeError, OSError, wgpu.GPUError) as error:
        warnings.warn(f"GPU unavailable for vocal reduction: {error}", RuntimeWarning)
        return None


def compatible(spectrum, graph):
    if (spectrum.ndim != 2 or spectrum.dtype != np.float32 or not spectrum.size or
            graph.format not in ("csr", "csc") or graph.shape != (spectrum.shape[1],) * 2):
        return False
    # Reject extreme and subnormal inputs rather than silently rounding them on
    # different GPU architectures. Normal nonnegative spectral magnitudes fit.
    f32 = np.finfo(np.float32)
    return (spectrum.min() >= 0 and spectrum.max() <= f32.max / 2 and
            not np.any((spectrum > 0) & (spectrum < 2 * f32.tiny)) and
            np.diff(graph.indptr).max(initial=0) <= _MAX_DEGREE and
            4 * (graph.indices.size + graph.indptr.size) <= _GRAPH_BYTES)


def gpu_median(spectrum, graph, device, *, tile_bytes=_TILE_BYTES):
    """GPU buffers are limited to one input/output tile and a compact graph."""
    if not compatible(spectrum, graph):
        raise ValueError("incompatible GPU vocal reduction input")
    if not isinstance(tile_bytes, int) or tile_bytes < spectrum.shape[1] * 4:
        raise ValueError("tile budget cannot hold one frequency row")
    import wgpu
    count = int(np.diff(graph.indptr).max(initial=0))
    if count == 0:
        return spectrum.copy()
    slots = 1 << (count - 1).bit_length()
    n = spectrum.shape[1]
    limits = device.limits
    buffer_bytes = min(limits["max-storage-buffer-binding-size"], limits["max-buffer-size"])
    max_groups = limits["max-compute-workgroups-per-dimension"]
    if n > max_groups or max(4 * graph.indices.size, 4 * graph.indptr.size, n * 4) > buffer_bytes:
        raise RuntimeError("GPU device limits cannot hold the recurrence graph")
    chunk = min(128, max_groups, min(tile_bytes, _TILE_BYTES, buffer_bytes) // (n * 4))
    result = np.empty_like(spectrum)
    storage = wgpu.BufferUsage.STORAGE
    pointers = targets = None
    try:
        shader = device.create_shader_module(code=_SHADER)
        pipeline = device.create_compute_pipeline(layout="auto", compute={
            "module": shader, "entry_point": "main", "constants": {"slots": slots}})
        layout = pipeline.get_bind_group_layout(0)
        pointers = device.create_buffer_with_data(data=np.asarray(graph.indptr, dtype=np.uint32), usage=storage)
        targets = device.create_buffer_with_data(data=np.asarray(graph.indices, dtype=np.uint32), usage=storage)
        for start in range(0, spectrum.shape[0], chunk):
            source = np.ascontiguousarray(spectrum[start:start + chunk])
            inp = out = None
            try:
                inp = device.create_buffer_with_data(data=source, usage=storage)
                out = device.create_buffer(size=source.nbytes, usage=storage | wgpu.BufferUsage.COPY_SRC)
                buffers = (inp, pointers, targets, out)
                bindings = [{"binding": index, "resource": {"buffer": buf, "offset": 0, "size": buf.size}}
                            for index, buf in enumerate(buffers)]
                group = device.create_bind_group(layout=layout, entries=bindings)
                encoder = device.create_command_encoder()
                compute = encoder.begin_compute_pass()
                compute.set_pipeline(pipeline)
                compute.set_bind_group(0, group)
                compute.dispatch_workgroups(n, source.shape[0], 1)
                compute.end()
                device.queue.submit([encoder.finish()])
                # Synchronous readback establishes completion before freeing the tile.
                data = device.queue.read_buffer(out)
                result[start:start + source.shape[0]] = np.asarray(data.cast("f", shape=source.shape))
            finally:
                for buf in (inp, out):
                    if buf is not None:
                        buf.destroy()
    except wgpu.GPUError as error:
        raise RuntimeError(f"WebGPU reduction failed: {error}") from error
    finally:
        for buf in (pointers, targets):
            if buf is not None:
                buf.destroy()
    return result

defmodule Beatgrid.Audio.PythonEnv do
  @moduledoc """
  Environment for the local Python/librosa scripts.

  Each process is pinned to one thread: numpy/numba/BLAS otherwise spawn a thread
  per core PER process, so concurrent analyses oversubscribe the CPU and stutter.
  Oban queue concurrency provides the parallelism instead. `VECLIB_MAXIMUM_THREADS`
  covers macOS's Accelerate/vecLib backend.
  """

  @thread_env [
    {"OMP_NUM_THREADS", "1"},
    {"OPENBLAS_NUM_THREADS", "1"},
    {"MKL_NUM_THREADS", "1"},
    {"NUMEXPR_NUM_THREADS", "1"},
    {"NUMBA_NUM_THREADS", "1"},
    {"VECLIB_MAXIMUM_THREADS", "1"}
  ]

  @spec single_thread() :: [{String.t(), String.t()}]
  def single_thread, do: @thread_env
end

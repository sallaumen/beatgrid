defmodule Beatgrid.Video.FrameSampler do
  @moduledoc "Port for OCR frame sampling: download a low-res video, extract frames locally, tile into montages."

  @doc "Download a low-res (<=720p) copy of the video into dir; returns the local file path."
  @callback download_video(url :: String.t(), dir :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "Extract a cropped lower-third frame every interval_ms from a LOCAL video file into dir. Returns sorted frame paths (frame k, 0-indexed, is at k*interval_ms)."
  @callback extract_frames(
              video_path :: String.t(),
              opts :: %{interval_ms: integer(), dir: String.t()}
            ) ::
              {:ok, [String.t()]} | {:error, term()}

  @doc "Tile already-cropped local frames into one montage image (reading order)."
  @callback montage(frame_paths :: [String.t()], dest :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "A finished local video, shared by the initial download and job retries."
  @spec completed_video(Path.t()) :: Path.t() | nil
  def completed_video(dir) do
    # Only exact container names qualify. Fragments and metadata can outlive
    # their downloader and not all of them have a .part suffix.
    ~w(mp4 webm mkv mov m4v flv avi ts 3gp)
    |> Stream.map(&Path.join(dir, "video." <> &1))
    |> Enum.find(&complete_file?/1)
  end

  @doc "Enumerate a contiguous image sequence without interpreting the directory as a glob."
  @spec frames(Path.t()) :: {:ok, [Path.t()]} | {:error, term()}
  def frames(dir) do
    with {:ok, names} <- File.ls(dir) do
      names
      |> Enum.filter(&Regex.match?(~r/^f[0-9]{5,}\.jpg\z/, &1))
      |> Enum.sort_by(&{byte_size(&1), &1})
      |> frame_paths(dir)
    end
  end

  defp frame_paths([], _dir), do: {:error, :no_frames}

  defp frame_paths(names, dir) do
    # OCR assigns the timestamp from the list index. Skipping a gap would
    # shift every subsequent tile back by one or more sampling intervals.
    paths = Enum.map(names, &Path.join(dir, &1))

    if Enum.with_index(paths, 1) |> Enum.all?(&expected_frame?/1),
      do: {:ok, paths},
      else: {:error, :incomplete_frames}
  end

  defp expected_frame?({path, index}) do
    number = index |> Integer.to_string() |> String.pad_leading(5, "0")
    Path.basename(path) == "f#{number}.jpg" and complete_file?(path)
  end

  defp complete_file?(path) do
    match?({:ok, %{type: :regular, size: n}} when n > 0, File.lstat(path))
  end
end

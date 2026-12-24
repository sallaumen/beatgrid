defmodule BeatgridWeb.AudioController do
  @moduledoc """
  Streams a track's audio file from the library root so the review UI can preview
  it in the browser. Supports HTTP Range requests (206) so the player can seek
  (e.g. skip the first 20 seconds) without downloading the whole file.
  """
  use BeatgridWeb, :controller

  # Sobelow reads @sobelow_skip from the AST; persist it so the Elixir compiler
  # doesn't warn it's an "unused" module attribute.
  Module.register_attribute(__MODULE__, :sobelow_skip, persist: true)

  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Mixes
  alias Beatgrid.Operations

  @waveform Application.compile_env!(:beatgrid, [Beatgrid.Audio.Waveform, :adapter])

  # `size` names the file a deck started with. Gain can replace it while the record plays,
  # and the byte the browser asks for next would be another moment of the new file.
  def show(conn, %{"id" => id} = params) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = track <- Tracks.get(id),
         path = started_with(track, params["size"]),
         true <- within_root?(path) and File.exists?(path) do
      serve(conn, path)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  @wave_points 600

  # How loud the recording is along its length, one byte per point. The page asks with
  # the row's version in the query, so the browser may keep the answer.
  #
  # Reviewed false-positive: fixed-size bytes computed from the file, sent as octet-stream.
  @sobelow_skip ["XSS.SendResp"]
  def waveform(conn, %{"id" => id}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{rel_path: rel} <- Tracks.get(id),
         path = Path.join(Library.library_root(), rel),
         true <- within_root?(path) and File.exists?(path),
         {:ok, levels} <- @waveform.read(path, @wave_points) do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header("cache-control", "private, max-age=604800")
      |> send_resp(200, levels)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  defp started_with(track, size) do
    current = Path.join(Library.library_root(), track.rel_path)

    with true <- is_binary(size) and size != size_of(current),
         backup when is_binary(backup) <- Operations.latest_gain_backup(track.id),
         original = Path.join(Library.library_root(), backup),
         ^size <- size_of(original) do
      original
    else
      _ -> current
    end
  end

  defp size_of(path) do
    with {:ok, %{size: size}} <- File.stat(path), do: Integer.to_string(size)
  end

  def original(conn, %{"id" => id}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{id: track_id} <- Tracks.get(id),
         backup_rel_path when is_binary(backup_rel_path) <-
           Operations.latest_gain_backup(track_id),
         path = Path.join(Library.library_root(), backup_rel_path),
         true <- within_root?(path) and File.exists?(path) do
      serve(conn, path)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  # A loose file the Resgate offers to put in a ghost's place. Served only while
  # it is one of that track's candidates, so `rel` cannot name any other file.
  def candidate(conn, %{"id" => id, "rel" => rel}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = track <- Tracks.get(id),
         true <- Enum.any?(Beatgrid.Rescue.candidates(track), &(&1.rel == rel)),
         path = Path.join(Library.library_root(), rel),
         true <- within_root?(path) and File.exists?(path) do
      serve(conn, path)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  def candidate(conn, _params), do: conn |> put_status(:not_found) |> text("Not found")

  # A range preview (`?from=&to=`) is cut server-side and streamed whole: the
  # browser's own seeking on a long VBR mp3 drifts by minutes, so a recorte can
  # only be judged by hearing the exact bytes we would save.
  #
  # Reviewed false-positive: the body is mp3 bytes produced by ffmpeg from a
  # DB-held path (never request input), served under a fixed audio/mpeg type.
  @sobelow_skip ["XSS.SendResp"]
  def mix(conn, %{"id" => id, "from" => from, "to" => to}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{} = mix <- Mixes.get_mix(id),
         {:ok, audio} <- Mixes.preview_cut(mix, parse_ms(from), parse_ms(to)) do
      serve_binary(conn, audio)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  def mix(conn, %{"id" => id}) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         %{audio_path: path} when is_binary(path) <- Mixes.get_mix(id),
         true <- within_root?(path) and File.exists?(path) do
      serve(conn, path)
    else
      _ -> conn |> put_status(:not_found) |> text("Not found")
    end
  end

  defp parse_ms(value) do
    case Integer.parse(to_string(value)) do
      {ms, _rest} -> ms
      :error -> nil
    end
  end

  defp within_root?(path) do
    root = Path.expand(Library.library_root())
    expanded = Path.expand(path)
    # Trailing-separator guard so a sibling dir sharing the prefix (".../lib-evil")
    # can't pass a bare String.starts_with? check.
    expanded == root or String.starts_with?(expanded, root <> "/")
  end

  # Reviewed false-positives: `path` is `library_root <> track.rel_path` (DB data,
  # not request input) and is fenced by `within_root?/1`; the content type is a
  # known MIME derived from that path. Safe to serve.
  @sobelow_skip ["Traversal.SendFile", "XSS.ContentType"]
  defp serve(conn, path) do
    size = File.stat!(path).size

    conn =
      conn
      |> put_resp_content_type(MIME.from_path(path), nil)
      |> put_resp_header("accept-ranges", "bytes")

    case get_req_header(conn, "range") do
      ["bytes=" <> spec] ->
        case parse_range(spec, size) do
          {:ok, offset, length} ->
            conn
            |> put_resp_header("content-range", "bytes #{offset}-#{offset + length - 1}/#{size}")
            |> send_file(206, path, offset, length)

          :unsatisfiable ->
            conn
            |> put_resp_header("content-range", "bytes */#{size}")
            |> send_resp(416, "")

          :invalid ->
            send_file(conn, 200, path)
        end

      _ ->
        send_file(conn, 200, path)
    end
  end

  # Same Range contract as `serve/2`, for audio we hold in memory. Without
  # `accept-ranges` (and a real 206) the browser marks the media unseekable and
  # clicking the player's progress bar does nothing.
  #
  # Reviewed false-positive: mp3 bytes from ffmpeg, fixed audio/mpeg type.
  @sobelow_skip ["XSS.SendResp"]
  defp serve_binary(conn, audio) do
    size = byte_size(audio)

    conn =
      conn
      |> put_resp_header("content-type", "audio/mpeg")
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header("cache-control", "no-store")

    case get_req_header(conn, "range") do
      ["bytes=" <> spec] ->
        case parse_range(spec, size) do
          {:ok, offset, length} ->
            conn
            |> put_resp_header("content-range", "bytes #{offset}-#{offset + length - 1}/#{size}")
            |> send_resp(206, :binary.part(audio, offset, length))

          :unsatisfiable ->
            conn
            |> put_resp_header("content-range", "bytes */#{size}")
            |> send_resp(416, "")

          :invalid ->
            send_resp(conn, 200, audio)
        end

      _no_range ->
        send_resp(conn, 200, audio)
    end
  end

  defp parse_range(spec, size) do
    spec =
      spec
      |> String.split(",", parts: 2)
      |> List.first()
      |> String.trim()

    case String.split(spec, "-", parts: 2) do
      ["", suffix] ->
        suffix_range(parse_non_negative(suffix), size)

      [start, ""] ->
        open_range(parse_non_negative(start), size)

      [start, finish] ->
        closed_range(parse_non_negative(start), parse_non_negative(finish), size)

      _ ->
        :invalid
    end
  end

  defp parse_non_negative(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> :error
    end
  end

  defp suffix_range({:ok, suffix}, size) when suffix > 0 and size > 0 do
    offset = max(size - suffix, 0)
    {:ok, offset, size - offset}
  end

  defp suffix_range({:ok, _suffix}, _size), do: :unsatisfiable
  defp suffix_range(:error, _size), do: :invalid

  defp open_range({:ok, start}, size) when start < size and size > 0,
    do: {:ok, start, size - start}

  defp open_range({:ok, _start}, _size), do: :unsatisfiable
  defp open_range(:error, _size), do: :invalid

  defp closed_range({:ok, start}, {:ok, finish}, size)
       when start <= finish and start < size and size > 0 do
    finish = min(finish, size - 1)
    {:ok, start, finish - start + 1}
  end

  defp closed_range({:ok, _start}, {:ok, _finish}, _size), do: :unsatisfiable
  defp closed_range(_start, _finish, _size), do: :invalid
end

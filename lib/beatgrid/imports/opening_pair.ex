defmodule Beatgrid.Imports.OpeningPair do
  @moduledoc "Build a connected set from the first two distinct, exact matches on an import receipt."

  alias Beatgrid.{Error, Library, Playback, Sets}
  alias Beatgrid.Library.{Health, Tracks}
  alias Beatgrid.Sets.RecSet

  @type row :: %{filename: String.t(), sha: String.t() | nil, ids: [Ecto.UUID.t()]}

  @spec preview([row()] | nil) :: [row()] | nil
  def preview(receipt) do
    receipt
    |> List.wrap()
    |> Stream.filter(&match?(%{ids: [_]}, &1))
    |> Stream.uniq_by(& &1.ids)
    |> Enum.take(2)
    |> case do
      [_, _] = pair -> pair
      _ -> nil
    end
  end

  @doc "Revalidate both displayed identities without substituting another track on a stale receipt."
  @spec create([row()], :local_import) :: {:ok, RecSet.t()} | {:error, Error.t()}
  def create([%{ids: [a]} = first, %{ids: [b]} = second], :local_import) when a != b do
    matches = Tracks.present_track_ids_by_hashes([first.sha, second.sha])
    tracks = Tracks.list_by(ids: [a, b], status: :present) |> Map.new(&{&1.id, &1})

    cond do
      Playback.quiet_mode_active?() or not is_nil(Playback.now_playing().track_id) ->
        {:error,
         Error.new(
           :busy,
           "Áudio em uso. Ao terminar, feche o player ou encerre a sessão na cabine e tente de novo."
         )}

      available?(first, tracks[a], matches) and available?(second, tracks[b], matches) ->
        name = RecSet.merged_name(Path.rootname(first.filename), Path.rootname(second.filename))

        case Sets.create_filled(name, [tracks[a], tracks[b]]) do
          {:ok, _} = created ->
            created

          {:error, _} ->
            {:error, Error.new(:set_failed, "Não foi possível criar o set. Tente de novo.")}
        end

      true ->
        {:error,
         Error.new(
           :changed,
           "Uma faixa mudou ou está indisponível. Confira as cópias na Biblioteca."
         )}
    end
  end

  defp available?(_row, nil, _matches), do: false

  defp available?(row, track, matches) do
    matches[row.sha] == row.ids and track.content_sha256 == row.sha and
      is_nil(Health.blocking_problem(track)) and present_on_disk?(track)
  end

  # A receipt can outlive its files. Stat the two copies without decoding them.
  defp present_on_disk?(track) do
    root = Path.expand(Library.library_root())
    path = Path.expand(track.rel_path, root)

    with true <- String.starts_with?(path, root <> "/"),
         {:ok, %{type: :regular, size: size, access: access}} <- File.stat(path) do
      access in [:read, :read_write] and size > 0 and size == track.file_size_bytes
    else
      _ -> false
    end
  end
end

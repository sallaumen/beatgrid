defmodule Beatgrid.Library.TrackLyricsQuery do
  @moduledoc "All reads for `Beatgrid.Library.TrackLyrics`."

  import Ecto.Query

  alias Beatgrid.Library.{Track, TrackLyrics}
  alias Beatgrid.Repo

  @spec for_track(Ecto.UUID.t()) :: TrackLyrics.t() | nil
  def for_track(track_id), do: Repo.get_by(TrackLyrics, track_id: track_id)

  @doc """
  Every present track with the file signature its stored lyrics were made from
  (`nil` when it was never transcribed). The caller compares it with the disk.
  """
  @spec present_with_lyrics_file() ::
          [%{id: Ecto.UUID.t(), rel_path: String.t(), file: map() | nil}]
  def present_with_lyrics_file do
    from(t in Track,
      left_join: l in TrackLyrics,
      on: l.track_id == t.id,
      where: t.status == :present,
      order_by: t.rel_path,
      select: %{id: t.id, rel_path: t.rel_path, file: l.file}
    )
    |> Repo.all()
  end
end

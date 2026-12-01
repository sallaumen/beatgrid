defmodule Beatgrid.Library.TrackLyricsQuery do
  @moduledoc "All reads for `Beatgrid.Library.TrackLyrics`."

  import Ecto.Query

  alias Beatgrid.Library.{Track, TrackLyrics}
  alias Beatgrid.Repo

  @spec for_track(Ecto.UUID.t()) :: TrackLyrics.t() | nil
  def for_track(track_id), do: Repo.get_by(TrackLyrics, track_id: track_id)

  @doc "Present tracks that have never been transcribed."
  @spec untranscribed_present() :: [Track.t()]
  def untranscribed_present do
    from(t in Track,
      left_join: l in TrackLyrics,
      on: l.track_id == t.id,
      where: t.status == :present and is_nil(l.id),
      order_by: t.rel_path
    )
    |> Repo.all()
  end

  @spec progress() :: %{transcribed: non_neg_integer(), total: non_neg_integer()}
  def progress do
    from(t in Track,
      left_join: l in TrackLyrics,
      on: l.track_id == t.id,
      where: t.status == :present,
      select: %{transcribed: count(l.id), total: count(t.id)}
    )
    |> Repo.one()
  end
end

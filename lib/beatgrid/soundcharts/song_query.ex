defmodule Beatgrid.Soundcharts.SongQuery do
  @moduledoc "All reads for `Beatgrid.Soundcharts.Song`."

  alias Beatgrid.Repo
  alias Beatgrid.Soundcharts.Song

  @spec get_by_sc_uuid(String.t()) :: Song.t() | nil
  def get_by_sc_uuid(sc_uuid), do: Repo.get_by(Song, sc_uuid: sc_uuid)
end

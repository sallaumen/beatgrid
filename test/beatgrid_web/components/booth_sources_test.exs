defmodule BeatgridWeb.BoothSourcesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Track
  alias BeatgridWeb.BoothTracks

  test "both crates display the recording's effective tempo and key" do
    track = %Track{
      id: Ecto.UUID.generate(),
      filename: "sina.mp3",
      rel_path: "Baile/sina.mp3",
      tag_title: "Sina",
      bpm_manual: 101.0,
      bpm_detected: 98.0,
      camelot_manual: "8A",
      camelot_detected: "7A",
      soundcharts_song: nil
    }

    set = %{id: Ecto.UUID.generate(), name: "Baile"}
    entry = %{track: track, position: 1, transition: nil}

    for html <- [
          render_component(&BoothTracks.queue_panel/1, set: set, entries: [entry]),
          render_component(&BoothTracks.library_panel/1, lib_tracks: [track])
        ] do
      row = html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-dj-entry]")
      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-bpm")) =~ "101"
      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-key")) =~ "8A"
    end
  end
end

defmodule BeatgridWeb.BoothSourcesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Track
  alias BeatgridWeb.BoothLibrary
  alias BeatgridWeb.BoothTracks

  defp library(track) do
    render_component(&BoothTracks.library_panel/1,
      crate: %BoothLibrary{tracks: [track], total: 1},
      folders: []
    )
  end

  test "the wide catalog identifies the on-disk folder and duration of a recording" do
    track = %Track{
      id: Ecto.UUID.generate(),
      filename: "Sina.mp3",
      rel_path: "Baile/Ao vivo/Sina.mp3",
      duration_ms: 137_800,
      soundcharts_song: nil
    }

    for {recording, folder, duration} <- [
          {track, "Baile/Ao vivo", "2:17"},
          {%{track | rel_path: "Sina.mp3", duration_ms: nil}, "Raiz", "—"}
        ] do
      html = library(recording)
      row = html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-dj-entry]")
      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-folder")) |> String.trim() == folder

      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-duration")) |> String.trim() ==
               duration
    end
  end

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
          library(track)
        ] do
      row = html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-dj-entry]")
      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-bpm")) =~ "101"
      assert LazyHTML.text(LazyHTML.query(row, ".dj-source-key")) =~ "8A"
    end
  end
end

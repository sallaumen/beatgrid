defmodule BeatgridWeb.LibraryReadBudgetTest do
  use BeatgridWeb.ConnCase, async: false

  import Beatgrid.Factory
  import Phoenix.LiveViewTest

  alias Beatgrid.Library.Health
  alias Beatgrid.Sets
  alias BeatgridWeb.Navigation

  setup :isolate_library_root

  setup do
    handle = make_ref()
    :ok = :telemetry.attach(handle, [:beatgrid, :repo, :query], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(handle) end)
    :ok
  end

  @doc false
  def observe(_, _, %{source: "tracks", query: query}, observer) do
    send(observer, {:tracks, self(), query})
  end

  def observe(_, _, _, _), do: :ok

  test "the navigation count reads one scalar and counts each blocking issue once" do
    insert(:track, integrity_status: :missing_file, quality_issues: [:corrupt])
    insert(:track, integrity_status: :corrupt, quality_issues: [:corrupt])
    insert(:track, status: :quarantined, integrity_status: :missing_file)
    insert(:track, quality_issues: [:truncated])
    expected = Health.counts()
    reads(self())
    assert Navigation.blocked_count() == 3
    assert expected.missing_file + expected.corrupt == 3
    assert [query] = reads(self())
    assert query =~ "count("
    refute query =~ "track_lyrics"
  end

  test "a closed shortlist never ranks the pool, including after a change", %{conn: conn} do
    song = insert(:track, bpm_detected: 108.0)
    {:ok, set} = Sets.create("Noite")
    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    refute ranked?(view)
    render_hook(view, "toggle_harmonic", %{})
    refute ranked?(view)
    render_hook(view, "open_wide_catalog", %{"panels" => ["candidates"]})
    assert ranked?(view)
    assert has_element?(view, "#set-candidate-#{song.id}")
    render_hook(view, "open_wide_catalog", %{"panels" => ["search"]})
    refute ranked?(view)
    render_click(element(view, "#set-panel-toggle-candidates"))
    render_hook(view, "reset_console", %{})
    refute ranked?(view)
    render_click(element(view, "#set-panel-toggle-candidates"))
    assert ranked?(view)
    assert has_element?(view, "#set-candidate-#{song.id}")
  end

  test "a closed shortlist distinguishes set recordings once without ranking", %{conn: conn} do
    original = insert(:track, filename: "Forró.mp3", norm_title: "")
    insert(:track, filename: "Forro.mp3", norm_title: "")
    other = insert(:track, tag_title: "Forró.mp3", tag_artist: "Maria")
    {:ok, set} = Sets.create_filled("Baile", [original, other])

    {:ok, view, _} = live(conn, ~p"/set/#{set.id}")
    assert has_element?(view, "#set-track-#{original.id} .recording-path", original.rel_path)
    refute has_element?(view, "#set-track-#{other.id} .recording-path")
    refute ranked?(view)

    render_hook(view, "toggle_harmonic", %{})
    assert reads(view.pid) == []
    assert has_element?(view, "#set-track-#{original.id} .recording-path", original.rel_path)
  end

  test "the initial document leaves full counts to the connected list", %{conn: conn} do
    insert(:track, integrity_status: :missing_file)
    reads(self())
    html = conn |> get("/") |> html_response(200)
    assert html =~ "library-problems"
    refute Enum.any?(reads(self()), &full_health?/1)
  end

  test "Mixagem only reads page health until the collection filters open", %{conn: conn} do
    insert(:track, integrity_status: :missing_file)
    {:ok, view, _} = live(conn, "/?view=mix")
    refute Enum.any?(reads(view.pid), &full_health?/1)
    render_hook(view, "switch_filter_section", %{"section" => "collection"})
    assert has_element?(view, "#library-problems button[phx-value-problem=missing_file]", "1")
    assert Enum.count(reads(view.pid), &full_health?/1) == 1
  end

  defp full_health?(sql),
    do: sql =~ "track_lyrics" and sql =~ "duplicate_members" and not (sql =~ "ANY(")

  defp ranked?(view) do
    Enum.any?(reads(view.pid), &String.contains?(&1, ~s("bpm_detected" IS NULL)))
  end

  defp reads(pid) do
    receive do
      {:tracks, ^pid, sql} -> [sql | reads(pid)]
    after
      0 -> []
    end
  end
end

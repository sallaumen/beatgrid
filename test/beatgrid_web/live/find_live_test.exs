defmodule BeatgridWeb.FindLiveTest do
  # async: false: the field reads the global now-playing pointer.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.{Playback, Sets}

  setup %{conn: conn} do
    Playback.clear_now_playing()
    on_exit(&Playback.clear_now_playing/0)

    song =
      insert(:track,
        tag_title: "Xote da varanda",
        tag_artist: "Trio Pé na Brasa",
        norm_title: "xote da varanda",
        norm_artist: "trio pe na brasa",
        bpm_manual: 88.0,
        duration_ms: 185_000
      )

    {:ok, page, _html} = live(conn, ~p"/importados")
    %{find: find_live_child(page, "find-view"), song: song}
  end

  defp open(find, params \\ %{}),
    do: render_hook(find, "open", Map.merge(%{"path" => "/importados"}, params))

  defp options(find) do
    find
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[role=option] .find-label")
    |> Enum.map(&LazyHTML.text/1)
  end

  test "a request goes directly to the set picker, without picking a stale id", %{
    find: find,
    song: song
  } do
    {:ok, _} = Sets.create("Baile da varanda")
    open(find, %{"pick" => song.id})
    assert has_element?(find, "#find-root[data-step=set]")
    assert "Baile da varanda" in options(find)
    open(find, %{"pick" => Ecto.UUID.generate()})
    assert has_element?(find, "#find-root[data-step=find]")
  end

  test "reads nothing until it opens, then starts from what arrived last", %{find: find} do
    assert options(find) == []
    open(find)
    assert ["Xote da varanda", "Biblioteca" | _screens] = options(find)
  end

  test "finds by loose words, in any order and without accents", %{find: find} do
    open(find)
    render_hook(find, "find", %{"q" => "varanda pe"})
    assert options(find) == ["Xote da varanda"]

    render_hook(find, "find", %{"q" => "duplic"})
    assert options(find) == ["Duplicatas"]

    assert render_hook(find, "find", %{"q" => "zzz"}) =~ "Nada com “zzz”"
  end

  test "takes a song to a set, says so, and takes it back", %{find: find, song: song} do
    {:ok, friday} = Sets.create("Baile de sexta")
    {:ok, _saturday} = Sets.create("Sábado")
    open(find, %{"set" => friday.id})

    render_hook(find, "pick_track", %{"id" => song.id})
    assert options(find) == ["Ouvir", "Pôr num set…", "Abrir a faixa"]

    # The set of the page comes first, ahead of the newest one.
    render_hook(find, "choose_set", %{})
    assert options(find) == ["Baile de sexta", "Sábado"]
    render_hook(find, "find", %{"q" => "sabado"})
    assert options(find) == ["Sábado"]

    assert render_hook(find, "add", %{"id" => friday.id}) =~ "Entrou no fim de"
    assert Sets.member?(friday.id, song.id)
    assert has_element?(find, ~s|a[href="/set/#{friday.id}?faixa=#{song.id}"]|, "Ver no set")

    assert render_hook(find, "undo", %{}) =~ "saiu de “Baile de sexta”"
    refute Sets.member?(friday.id, song.id)
  end

  test "a song already there is not added twice nor offered back", %{find: find, song: song} do
    {:ok, set} = Sets.create_filled("Baile de sexta", [song])
    open(find)
    render_hook(find, "pick_track", %{"id" => song.id})

    assert render_hook(find, "add", %{"id" => set.id}) =~ "Já estava em"
    refute "Desfazer" in options(find)
  end

  test "offers the passage the song ties together and takes it there", %{find: find, song: song} do
    [slow, slower, fast, faster] =
      for {title, bpm} <- [{"Lenta", 84.0}, {"Mansa", 86.0}, {"Ligeira", 96.0}, {"Corrida", 98.0}],
          do: insert(:track, tag_title: title, bpm_manual: bpm, camelot_manual: "8A")

    {:ok, _} =
      song
      |> Ecto.Changeset.change(camelot_manual: "8A", bpm_manual: 91.0)
      |> Beatgrid.Repo.update()

    {:ok, set} = Sets.create_filled("Baile", [slow, slower, fast, faster])
    open(find)
    render_hook(find, "pick_track", %{"id" => song.id})

    assert render_hook(find, "add", %{"id" => set.id}) =~ "entre Mansa e Ligeira"
    assert ["Levar para a 3, onde casa melhor", "Ver no set" | _rest] = options(find)

    assert render_hook(find, "place", %{}) =~ "Agora é a 3 de"

    assert Enum.map(Sets.entries(set), & &1.track.tag_title) ==
             ["Lenta", "Mansa", "Xote da varanda", "Ligeira", "Corrida"]

    refute "Levar para a 3, onde casa melhor" in options(find)
    assert "Desfazer" in options(find)
  end

  test "Esc walks back one step at a time", %{find: find, song: song} do
    open(find)
    render_hook(find, "pick_track", %{"id" => song.id})
    render_hook(find, "choose_set", %{})
    assert render_hook(find, "back", %{}) =~ ~s(data-step="track")
    assert render_hook(find, "back", %{}) =~ ~s(data-step="find")
  end

  test "what plays now comes first, and the booth offers no second sound", %{
    find: find,
    song: song
  } do
    insert(:track, tag_title: "Chegou depois")
    Playback.set_now_playing(%{track_id: song.id, set_id: nil})
    open(find, %{"path" => "/discotecagem"})
    assert ["Xote da varanda", "Chegou depois" | _screens] = options(find)

    render_hook(find, "pick_track", %{"id" => song.id})
    refute "Ouvir" in options(find)
    refute "Tocar em seguida" in options(find)
  end

  test "a booth with a queue open takes the song as the next one or the last", %{
    find: find,
    song: song
  } do
    open(find, %{"path" => "/discotecagem", "queue" => true})
    render_hook(find, "pick_track", %{"id" => song.id})
    assert ["Tocar em seguida", "Pôr no fim da fila", "Pôr num set…" | _rest] = options(find)

    assert find |> element("#find-option-0") |> render() =~ "beatgrid:queue"
  end

  test "a song that left the library meanwhile says so", %{find: find} do
    open(find)

    assert render_hook(find, "pick_track", %{"id" => Ecto.UUID.generate()}) =~
             "saiu da biblioteca"
  end
end

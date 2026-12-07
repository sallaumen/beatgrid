defmodule BeatgridWeb.LibraryNavigationTest do
  use ExUnit.Case, async: true

  alias BeatgridWeb.LibraryNavigation, as: Navigation

  test "round-trips all recognized flags, text, ranges and sort without importing or navigating away" do
    params = %{
      "search" => "Sina & Djavan",
      "genre_folder" => "mpb",
      "tag" => "Pico da pista",
      "confidence" => "high",
      "camelot" => "8A",
      "camelot_compatible" => "true",
      "unclassified" => "true",
      "gold" => "true",
      "rating_min" => "0",
      "rating_max" => "10",
      "bpm_min" => "90.5",
      "bpm_max" => "120",
      "energy_min" => "10",
      "energy_max" => "80",
      "sort" => "bpm",
      "dir" => "desc"
    }

    path = Navigation.path(Navigation.filters(params), Navigation.sort(params))
    assert URI.decode_query(URI.parse(path).query) == params
    assert Navigation.return_path(path) == path

    assert Navigation.return_path(path <> "&importar=1&redirect=https%3A%2F%2Fevil.example") ==
             path
  end

  test "an old truncated-file link reads as the Pendências filter for the same tracks" do
    assert Navigation.filters(%{"quality_issue" => "truncated"}) == %{problema: "truncated"}
    assert Navigation.return_path("/?quality_issue=truncated") == "/?problema=truncated"

    assert Navigation.filters(%{"quality_issue" => "low_bitrate"}) == %{
             quality_issue: "low_bitrate"
           }

    # A link that already names another Pendência keeps both conditions.
    both = %{"problema" => "no_bpm", "quality_issue" => "truncated"}
    assert Navigation.filters(both) == %{problema: "no_bpm", quality_issue: "truncated"}
  end

  test "retains an encoded fragment character when it belongs to a search term" do
    assert Navigation.return_path("/?search=Forr%C3%B3+%231") == "/?search=Forr%C3%B3+%231"
  end

  test "valid return focus is canonical and external paths never accept an offset" do
    id = Ecto.UUID.generate()
    previous = Ecto.UUID.generate()
    path = Navigation.focus_path("/?search=Sina", id)
    assert URI.decode_query(URI.parse(path).query) == %{"search" => "Sina", "focus" => id}
    assert Navigation.return_path(path) == path

    assert Navigation.return_path("/?search=Sina&focus=#{previous}&offset=999999") ==
             Navigation.focus_path("/?search=Sina", previous)

    assert Navigation.focus(%{"focus" => id}) == id
    assert Navigation.focus(%{"focus" => "sixteen-byte-key"}) == nil
    assert Navigation.return_path("/?search=Sina&focus=invalid&offset=999999") == "/?search=Sina"
  end

  test "rejects other destinations and invalid filter values" do
    for value <- [
          nil,
          %{},
          "https://evil.example/?search=X",
          "//evil.example/",
          "/track/1",
          "/importados?origem=local",
          "/?importar=1",
          "/#elsewhere",
          "/?search=Sina#fragment",
          "/./?search=Sina",
          "/%2F?search=Sina",
          "/\\?search=Sina",
          " /?search=Sina",
          "/?search=one two",
          "/?search=%invalid",
          "/?search=%FF",
          "/?search=%00",
          <<"/?search=", 255>>,
          "/?confidence=not_an_atom&gold=false&camelot=99Z&rating_min=bad&sort=unknown&dir=desc"
        ] do
      assert Navigation.return_path(value) == "/"
    end
  end

  test "the gain filter accepts only its one known value" do
    assert Navigation.filters(%{"gain" => "below_target"}) == %{gain: "below_target"}
    assert Navigation.filters(%{"gain" => "drop table"}) == %{}
    assert Navigation.path(%{gain: "below_target"}, {:artist, :asc}) == "/?gain=below_target"
  end
end

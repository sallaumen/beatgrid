defmodule Beatgrid.Soundcharts.HttpTest do
  # DataCase (sandboxed DB) because the real adapter resolves the active account
  # from the `api_calls` ledger before each call. async: false + an own-config setup
  # so a credentialed account is guaranteed regardless of other tests that mutate the
  # global Soundcharts.Http config (the adapter now refuses calls without credentials).
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Soundcharts.{Http, Response}

  setup do
    prev = Application.get_env(:beatgrid, Beatgrid.Soundcharts.Http)

    Application.put_env(:beatgrid, Beatgrid.Soundcharts.Http,
      req_options: [plug: {Req.Test, Beatgrid.Soundcharts.Http}],
      accounts: [%{id: "1", app_id: "test-app-id", api_key: "test-api-key"}]
    )

    on_exit(fn -> Application.put_env(:beatgrid, Beatgrid.Soundcharts.Http, prev) end)
    :ok
  end

  describe "search_song/1" do
    test "parses items and the x-quota-remaining header" do
      Req.Test.stub(Http, fn conn ->
        assert conn.request_path == "/api/v2/song/search/Disritmia"

        conn
        |> Plug.Conn.put_resp_header("x-quota-remaining", "987")
        |> Req.Test.json(%{
          "items" => [
            %{
              "uuid" => "u1",
              "name" => "Disritmia",
              "creditName" => "Casuarina",
              "releaseDate" => "2010-01-05T00:00:00+00:00"
            }
          ],
          "page" => %{"total" => 1}
        })
      end)

      assert {:ok, %Response{data: [item], quota_remaining: 987, status: 200}} =
               Http.search_song("Disritmia")

      assert item.uuid == "u1"
      assert item.credit_name == "Casuarina"
      assert item.release_date == ~D[2010-01-05]
    end

    test "a slash, question mark or hash in the title stays inside the search term" do
      test_pid = self()

      Req.Test.stub(Http, fn conn ->
        send(test_pid, {:requested, conn.request_path, conn.query_string})
        Req.Test.json(conn, %{"items" => []})
      end)

      for {term, segment} <- [
            {"Luiz Gonzaga Asa Branca / Juazeiro", "Luiz%20Gonzaga%20Asa%20Branca%20Juazeiro"},
            {"AC/DC Thunderstruck", "AC%20DC%20Thunderstruck"},
            {"Será? Ao Vivo #2", "Ser%C3%A1%3F%20Ao%20Vivo%20%232"}
          ] do
        assert {:ok, %Response{data: []}} = Http.search_song(term)
        assert_received {:requested, path, "offset=0&limit=20"}
        assert path == "/api/v2/song/search/" <> segment
      end
    end
  end

  describe "get_song/1" do
    test "parses the audio block, isrc, label and genres into song attrs" do
      Req.Test.stub(Http, fn conn ->
        assert conn.request_path == "/api/v2.25/song/u1"

        conn
        |> Plug.Conn.put_resp_header("x-quota-remaining", "986")
        |> Req.Test.json(%{
          "type" => "song",
          "object" => %{
            "uuid" => "u1",
            "name" => "Disritmia",
            "creditName" => "Casuarina",
            "isrc" => %{"value" => "BRKMM0900046"},
            "releaseDate" => "2010-01-05T00:00:00+00:00",
            "duration" => 215,
            "languageCode" => "pt-BR",
            "imageUrl" => "https://img/x.jpg",
            "mainArtists" => [%{"uuid" => "artist-uuid", "name" => "Casuarina"}],
            "genres" => [%{"root" => "latin", "sub" => ["forró", "samba"]}],
            "labels" => [%{"name" => "Agente Digital", "type" => "main"}],
            "audio" => %{
              "tempo" => 141.57,
              "key" => 11,
              "mode" => 0,
              "energy" => 0.63,
              "valence" => 0.87,
              "danceability" => 0.72,
              "loudness" => -7.2,
              "timeSignature" => 4
            }
          }
        })
      end)

      assert {:ok, %Response{data: attrs, quota_remaining: 986, status: 200}} =
               Http.get_song("u1")

      assert attrs.sc_uuid == "u1"
      assert attrs.isrc == "BRKMM0900046"
      assert attrs.release_date == ~D[2010-01-05]
      assert attrs.label == "Agente Digital"
      assert attrs.genres == ["latin"]
      assert attrs.subgenres == ["forró", "samba"]
      assert attrs.tempo_bpm == 141.57
      assert attrs.music_key == 11
      assert attrs.music_mode == 0
      assert attrs.energy == 0.63
      assert attrs.loudness == -7.2
      assert attrs.duration_seconds == 215
      assert attrs.time_signature == 4
      assert attrs.language_code == "pt-BR"
      assert attrs.image_url == "https://img/x.jpg"
      assert attrs.sc_artist_uuid == "artist-uuid"
      assert attrs.sc_artist_name == "Casuarina"
    end

    test "a song without label or main artist keeps the rest of the paid answer" do
      Req.Test.stub(Http, fn conn ->
        Req.Test.json(conn, %{
          "object" => %{
            "uuid" => "u1",
            "name" => "Disritmia",
            "labels" => nil,
            "mainArtists" => nil,
            "audio" => %{"tempo" => 141.57}
          }
        })
      end)

      assert {:ok, %Response{data: attrs}} = Http.get_song("u1")
      assert %{sc_uuid: "u1", label: nil, sc_artist_name: nil, tempo_bpm: 141.57} = attrs
    end
  end

  test "a non-2xx response becomes an :error tuple" do
    Req.Test.stub(Http, fn conn -> Plug.Conn.send_resp(conn, 404, "{}") end)
    assert {:error, {:http_error, 404, _body}} = Http.search_song("nope")
  end
end

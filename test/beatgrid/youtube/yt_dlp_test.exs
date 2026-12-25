defmodule Beatgrid.YouTube.YtDlpTest do
  use ExUnit.Case, async: false

  alias Beatgrid.YouTube.YtDlp

  describe "parse/2" do
    test "turns tab-separated print lines into items with derived paths" do
      out = "abc\tDjavan - Sina\thttps://youtu.be/abc\ndef\tLuiz - Asa\thttps://youtu.be/def\n"

      assert [
               %{path: "/inbox/abc.mp3", title: "Djavan - Sina", url: "https://youtu.be/abc"},
               %{path: "/inbox/def.mp3", title: "Luiz - Asa", url: "https://youtu.be/def"}
             ] = YtDlp.parse(out, "/inbox")
    end

    test "ignores malformed lines" do
      assert [] = YtDlp.parse("garbage-without-tabs\n", "/inbox")
    end

    test "parse extrai path/title/url/views/upload_date" do
      out = "abc\tDjavan - Sina\thttps://y/abc\t1234567\t20200115\n"
      assert [item] = YtDlp.parse(out, "/inbox")
      assert item.path == "/inbox/abc.mp3"
      assert item.title == "Djavan - Sina"
      assert item.url == "https://y/abc"
      assert item.views == 1_234_567
      assert item.upload_date == "20200115"
    end

    test "campos ausentes (NA) viram nil; linha curta degrada" do
      out = "abc\tT\thttps://y/abc\tNA\tNA\ndef\tU\thttps://y/def\n"
      assert [a, b] = YtDlp.parse(out, "/inbox")
      assert a.views == nil
      assert a.upload_date == nil
      assert b.views == nil
      assert b.upload_date == nil
    end

    test "the artist comes from YouTube Music, never from another channel's name" do
      line = "abc\tRindo à Toa\thttps://y/abc\t1\t20200101\t"

      for {credits, artist} <- [
            {"NA\tFalamansa - Topic", "Falamansa"},
            {"Falamansa\tForró Stream", "Falamansa"},
            {"NA\tForró Stream", nil},
            {"NA\tNA", nil}
          ] do
        assert [%{title: "Rindo à Toa", views: 1, artist: ^artist}] =
                 YtDlp.parse(line <> credits, "/inbox")
      end
    end

    test "views não-numérico vira nil" do
      out = "abc\tT\thttps://y/abc\t123abc\t20200115\n"
      assert [item] = YtDlp.parse(out, "/inbox")
      assert item.views == nil
    end
  end

  describe "parse_entries/1" do
    test "keeps the channel and running time of candidate versions when available" do
      assert [first, second] =
               YtDlp.parse_entries(
                 "aaaaaaaaaaa\tAo vivo\tNA\tNA\tTrio Oficial\t198\nbbbbbbbbbbb\tDisco\tNA\tNA\tNA\tNA"
               )

      assert %{channel: "Trio Oficial", duration_s: 198} = first
      assert %{channel: nil, duration_s: nil} = second
    end

    test "a temporary media address is never handed to the download worker" do
      assert [%{url: "https://www.youtube.com/watch?v=ZvODpklNB2c"}] =
               YtDlp.parse_entries(
                 "ZvODpklNB2c\tQueijinho\thttps://cdn.googlevideo.com/videoplayback?expire=1\tNA"
               )
    end

    test "parses flat-playlist tab lines into entries, carrying the playlist title" do
      out =
        "abc\tFirst Song\thttps://youtu.be/abc\tMinha Playlist\n" <>
          "def\tSecond\thttps://www.youtube.com/watch?v=def\tMinha Playlist\n"

      assert YtDlp.parse_entries(out) == [
               %{
                 id: "abc",
                 title: "First Song",
                 url: "https://youtu.be/abc",
                 playlist_title: "Minha Playlist"
               },
               %{
                 id: "def",
                 title: "Second",
                 url: "https://www.youtube.com/watch?v=def",
                 playlist_title: "Minha Playlist"
               }
             ]
    end

    test "falls back to a watch URL and a nil playlist title (single video, NA fields)" do
      out = "abc\tOnly Song\tNA\tNA\n"

      assert YtDlp.parse_entries(out) ==
               [
                 %{
                   id: "abc",
                   title: "Only Song",
                   url: "https://www.youtube.com/watch?v=abc",
                   playlist_title: nil
                 }
               ]
    end

    test "tolerates legacy 3-field lines (no playlist column) as a nil title" do
      out = "abc\tOnly Song\thttps://youtu.be/abc\n"

      assert YtDlp.parse_entries(out) ==
               [
                 %{
                   id: "abc",
                   title: "Only Song",
                   url: "https://youtu.be/abc",
                   playlist_title: nil
                 }
               ]
    end

    test "skips malformed lines" do
      assert YtDlp.parse_entries("garbage-without-tabs\n") == []
    end
  end

  describe "download/2" do
    @describetag :tmp_dir
    setup do
      previous = Application.get_env(:beatgrid, YtDlp, [])
      on_exit(fn -> Application.put_env(:beatgrid, YtDlp, previous) end)
    end

    defp fake(dir, body, cfg \\ []) do
      path = Path.join(dir, "fake_ytdlp")
      File.write!(path, "#!/bin/sh\n" <> body)
      File.chmod!(path, 0o755)
      Application.put_env(:beatgrid, YtDlp, Keyword.merge([executable: path], cfg))
      path
    end

    test "runs yt-dlp and returns parsed items", %{tmp_dir: dir} do
      fake(dir, ~s|printf 'abc\\tDjavan - Sina\\thttps://youtu.be/abc\\n'\n|)

      assert {:ok, [item]} = YtDlp.download("https://youtu.be/ZvODpklNB2c", dir)
      assert item.title == "Djavan - Sina"
      assert item.path == Path.join(dir, "abc.mp3")
    end

    test "asks yt-dlp who recorded the song", %{tmp_dir: dir} do
      # Fills in the template it is given, as yt-dlp does.
      fake(dir, """
      for arg; do
        case "$arg" in after_move:*)
          printf '%s\\n' "${arg#after_move:}" | sed \\
            -e 's/%(id)s/abc/' -e 's/%(title)s/Rindo à Toa/' -e 's/%(webpage_url)s/url/' \\
            -e 's/%(view_count)s/1/' -e 's/%(upload_date)s/20200101/' \\
            -e 's/%(artist)s/NA/' -e 's/%(channel)s/Falamansa - Topic/' ;;
        esac
      done
      """)

      assert {:ok, [%{title: "Rindo à Toa", artist: "Falamansa"}]} =
               YtDlp.download("https://youtu.be/ZvODpklNB2c", dir)
    end

    test "an explicit playlist can only be listed, never passed to a single download", %{
      tmp_dir: dir
    } do
      fake(dir, "exit 0")

      assert {:error, %Beatgrid.Error{code: :invalid_link}} =
               YtDlp.download("https://www.youtube.com/playlist?list=PLabc", dir)
    end

    test "missing configured executable retains the shell exit contract", %{tmp_dir: dir} do
      missing = Path.join(dir, "not-installed")
      Application.put_env(:beatgrid, YtDlp, executable: missing)
      # A missing absolute executable reports different shell exit statuses on macOS and Linux.
      {_, status} =
        System.cmd("/bin/sh", ["-c", ~s|exec "$@" < /dev/null|, "sh", missing],
          stderr_to_stdout: true
        )

      assert status in [126, 127]

      assert {:error, %Beatgrid.Error{code: :yt_dlp_exit, details: %{exit_code: ^status}}} =
               YtDlp.download("https://youtu.be/ZvODpklNB2c", dir)

      assert {:error, %Beatgrid.Error{code: :yt_dlp_exit, details: %{exit_code: ^status}}} =
               YtDlp.list_entries("https://www.youtube.com/playlist?list=PLabc")
    end

    test "timed-out downloads stop their local child processes", %{tmp_dir: dir} do
      ready = Path.join(dir, "ready")
      late = Path.join(dir, "late")

      fake(dir, ~s|(/bin/sleep 1; printf late > "#{late}") & printf ready > "#{ready}"; wait|,
        timeout_ms: 500
      )

      assert {:error, :timeout} = YtDlp.download("https://youtu.be/ZvODpklNB2c", dir)
      assert File.exists?(ready)
      Process.sleep(1_100)
      refute File.exists?(late)
    end

    test "returns {:error, :timeout} instead of hanging", %{tmp_dir: dir} do
      fake(dir, "sleep 5\n", timeout_ms: 200)
      assert {:error, :timeout} = YtDlp.download("https://youtu.be/ZvODpklNB2c", dir)
    end
  end
end

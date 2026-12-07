defmodule BeatgridWeb.MixLiveGateTest do
  # async: false — the gate flips the GLOBAL Audd config (api_token: nil).
  # Doing that from an async module races every concurrent test that reads the
  # token (Mixes.recognize_unnamed & friends) — the exact leak config/test.exs
  # warns about, and why this test lives outside the async MixLiveTest.
  use BeatgridWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  test "AudD recognize button + gate when no token", %{conn: conn} do
    original = Application.get_env(:beatgrid, Beatgrid.Recognition.Audd)

    on_exit(fn ->
      Application.put_env(:beatgrid, Beatgrid.Recognition.Audd, original || [])
    end)

    Application.put_env(:beatgrid, Beatgrid.Recognition.Audd, api_token: nil)

    mix = insert(:mix, status: :ready, audio_path: "/tmp/_Mixes/x.mp3")

    insert(:mix_segment,
      mix: mix,
      position: 0,
      start_ms: 0,
      end_ms: 60_000,
      artist: nil,
      title: nil
    )

    {:ok, _v, html} = live(conn, ~p"/sets-online/#{mix.id}")
    assert html =~ "Consultar 1 faixa nova"
    assert html =~ "AUDD_API_TOKEN"
  end

  # async: false for the same reason — these point the GLOBAL :library_root at a
  # tmp dir, so the purge never looks at the DJ's real _Mixes folder.
  describe "delete_audio" do
    setup :isolate_library_root

    @describetag :tmp_dir

    test "keeps the mix playable when the file cannot be removed", %{conn: conn, tmp_dir: tmp} do
      # A directory in the file's place: File.rm/1 fails on it without touching permissions.
      stuck = Path.join([tmp, "_Mixes", "stuck.mp3"])
      File.mkdir_p!(stuck)

      mix = insert(:mix, status: :ready, audio_path: stuck, audio_deleted_at: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert view |> element("button[phx-click=delete_audio]") |> render_click() =~
               "Não consegui apagar o áudio"

      assert {:error, %Beatgrid.Error{code: :mix_audio_not_removed}} =
               Beatgrid.Mixes.purge_audio(mix)

      reloaded = Beatgrid.Mixes.get_mix(mix.id)
      assert reloaded.audio_path == stuck
      assert reloaded.audio_deleted_at == nil
    end

    test "keeps the audio path when the cache belongs to a previous library root", %{
      conn: conn,
      tmp_dir: tmp
    } do
      old_path = Path.join([tmp, "Previous library", "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(old_path))
      File.write!(old_path, "previous mix")

      mix = insert(:mix, status: :ready, audio_path: old_path)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert view |> element("button[phx-click=delete_audio]") |> render_click() =~
               "Não consegui apagar o áudio"

      assert %{audio_path: ^old_path, audio_deleted_at: nil} = Beatgrid.Mixes.get_mix(mix.id)
      assert File.read!(old_path) == "previous mix"
    end

    test "a stale mix cannot forget the cache now stored in a different library", %{tmp_dir: tmp} do
      old_path = Path.join([tmp, "Previous library", "_Mixes", "set.mp3"])
      new_path = Path.join([tmp, "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(new_path))
      File.write!(new_path, "restored audio")
      mix = insert(:mix, status: :ready, audio_path: old_path)
      {:ok, _} = Beatgrid.Mixes.update_mix(mix, %{audio_path: new_path})

      assert {:error, %Beatgrid.Error{code: :mix_audio_changed}} = Beatgrid.Mixes.purge_audio(mix)
      assert %{audio_path: ^new_path, audio_deleted_at: nil} = Beatgrid.Mixes.get_mix(mix.id)
      assert File.read!(new_path) == "restored audio"
    end

    test "a click from the old button does not remove the restored audio after a progress update",
         %{
           conn: conn,
           tmp_dir: tmp
         } do
      old_path = Path.join([tmp, "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(old_path))
      File.write!(old_path, "old cache")
      mix = insert(:mix, status: :ready, audio_path: old_path)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      Mox.stub(Beatgrid.Mixes.SourceMock, :fetch, fn _, dir ->
        File.mkdir_p!(dir)
        File.write!(Path.join(dir, "set.mp3"), "restored audio")
        {:ok, %{audio_path: Path.join(dir, "set.mp3")}}
      end)

      new_root = Path.join(tmp, "New library")

      latest =
        Enum.reduce([new_root, new_root], mix, fn root, previous ->
          [attrs] =
            view
            |> render()
            |> LazyHTML.from_document()
            |> LazyHTML.query("button[phx-click=delete_audio]")
            |> LazyHTML.attributes()

          click = for {"phx-value-" <> key, val} <- attrs, into: %{}, do: {key, val}
          assert {:ok, purged} = Beatgrid.Mixes.purge_audio(previous)
          refute File.exists?(previous.audio_path)

          if previous.audio_path != old_path,
            do: refute(File.exists?(Path.dirname(previous.audio_path)))

          Application.put_env(:beatgrid, :library_root, root)
          assert {:ok, _} = Beatgrid.Mixes.redownload_audio(purged)
          assert %{success: 1} = Oban.drain_queue(queue: :mixes)
          current = Beatgrid.Mixes.get_mix(mix.id)
          refute current.audio_path == previous.audio_path
          render(view)

          assert render_click(view, "delete_audio", click) =~ "A cópia de áudio mudou"
          assert File.read!(current.audio_path) == "restored audio"
          assert Beatgrid.Mixes.get_mix(mix.id).audio_path == current.audio_path
          current
        end)

      partial = Path.join(Path.dirname(latest.audio_path), "another-file.part")
      File.write!(partial, "other content")
      view |> element("button[phx-click=delete_audio]") |> render_click()
      refute File.exists?(latest.audio_path)
      assert File.read!(partial) == "other content"
    end

    test "removes the file and records the purge", %{conn: conn, tmp_dir: tmp} do
      audio = Path.join([tmp, "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(audio))
      File.write!(audio, "mp3-bytes")

      mix = insert(:mix, status: :ready, audio_path: audio, audio_deleted_at: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert view |> element("button[phx-click=delete_audio]") |> render_click() =~
               "Áudio apagado (análise preservada)."

      refute File.exists?(audio)
      assert Beatgrid.Mixes.get_mix(mix.id).audio_deleted_at != nil
    end

    test "records the purge when the file is already gone", %{tmp_dir: tmp} do
      for cache <- [Path.join(tmp, "_Mixes"), Path.join([tmp, "Previous library", "_Mixes"])] do
        mix = insert(:mix, audio_path: Path.join(cache, "gone.mp3"))

        assert {:ok, %{audio_path: nil, audio_deleted_at: %DateTime{}}} =
                 Beatgrid.Mixes.purge_audio(mix)
      end
    end
  end
end

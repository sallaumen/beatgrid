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
    assert html =~ "Reconhecer faixas"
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

      assert render_click(view, "delete_audio") =~ "Não consegui apagar o áudio"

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

      assert render_click(view, "delete_audio") =~ "Não consegui apagar o áudio"
      assert %{audio_path: ^old_path, audio_deleted_at: nil} = Beatgrid.Mixes.get_mix(mix.id)
      assert File.read!(old_path) == "previous mix"
    end

    test "removes the file and records the purge", %{conn: conn, tmp_dir: tmp} do
      audio = Path.join([tmp, "_Mixes", "set.mp3"])
      File.mkdir_p!(Path.dirname(audio))
      File.write!(audio, "mp3-bytes")

      mix = insert(:mix, status: :ready, audio_path: audio, audio_deleted_at: nil)
      {:ok, view, _} = live(conn, ~p"/sets-online/#{mix.id}")

      assert render_click(view, "delete_audio") =~ "Áudio apagado (análise preservada)."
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

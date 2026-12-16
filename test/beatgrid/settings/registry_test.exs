defmodule Beatgrid.Settings.RegistryTest do
  # async: false — reads the owners' effective values through the global
  # Settings cache; every test starts (and leaves) it cold, no override set.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Settings
  alias Beatgrid.Settings.Registry

  setup do
    Settings.invalidate()
    on_exit(fn -> Settings.invalidate() end)
  end

  test "every entry's default matches the owner's real fallback (no override set)" do
    for entry <- Registry.all() do
      assert entry.effective.() == entry.default,
             "#{entry.key}: registry default #{entry.default} " <>
               "!= owner fallback #{entry.effective.()}"
    end
  end

  test "the catalog covers exactly the runtime tunables" do
    assert Enum.map(Registry.all(), & &1.key) == [
             :breather_gap_s,
             :breather_every,
             :backup_keep,
             :target_lufs,
             :gain_tolerance_db,
             :gold_view_threshold,
             :instrumental_min,
             :auto_file_confidence
           ]
  end

  describe "parse/2" do
    test "accepts in-range values in the DJ's notation, comma or point" do
      assert {:ok, -12.5} = Registry.parse(:target_lufs, "-12.5")
      assert {:ok, -12.5} = Registry.parse(:target_lufs, " -12,5 ")
      assert {:ok, -8.0} = Registry.parse(:target_lufs, "-8")
      assert {:ok, 2_000_000} = Registry.parse(:gold_view_threshold, "2000000")
      assert {:ok, 2_000_000} = Registry.parse(:gold_view_threshold, "2.000.000")
      assert {:ok, 0.35} = Registry.parse(:instrumental_min, "35")
      assert {:ok, 0.6} = Registry.parse(:instrumental_min, "60")
      assert {:ok, 0.8} = Registry.parse(:auto_file_confidence, "80")
    end

    test "rejects out-of-range, wrong-type and garbage" do
      assert :error = Registry.parse(:target_lufs, "0")
      assert :error = Registry.parse(:target_lufs, "-30")
      assert :error = Registry.parse(:instrumental_min, "150")
      assert :error = Registry.parse(:auto_file_confidence, "0")
      assert :error = Registry.parse(:auto_file_confidence, "49")
      assert :error = Registry.parse(:gold_view_threshold, "1.5")
      assert :error = Registry.parse(:gold_view_threshold, "1,5")
      assert :error = Registry.parse(:gold_view_threshold, "-1")
      assert :error = Registry.parse(:target_lufs, "abc")
      assert :error = Registry.parse(:target_lufs, "-12,5,1")
      assert :error = Registry.parse(:unknown_key, "1")
      assert :error = Registry.parse(:gain_tolerance_db, "0")
      assert :error = Registry.parse(:gain_tolerance_db, "12")
      assert {:ok, 0.1} = Registry.parse(:gain_tolerance_db, "0,1")
    end
  end

  describe "display/2" do
    test "writes each value the way parse/2 reads it back, without changing it" do
      samples = %{
        target_lufs: [-10.0, -12.75, -14.0],
        gain_tolerance_db: [0.7, 1.0, 2.25],
        breather_gap_s: [4.0, 5.0],
        breather_every: [3, 4],
        backup_keep: [14],
        gold_view_threshold: [0, 999, 1_000_000, 12_345_678],
        instrumental_min: [0.1, 0.6, 0.35, 0.57, 0.125, 1.0, 0.0],
        auto_file_confidence: [0.8, 0.5, 0.95]
      }

      for entry <- Registry.all(), value <- Map.fetch!(samples, entry.key) do
        assert Registry.parse(entry.key, Registry.display(entry, value)) == {:ok, value}
      end
    end

    test "uses pt-BR separators and percentages" do
      shown = fn key, value -> Registry.display(Registry.by_param(key), value) end

      assert shown.("target_lufs", -10.0) == "-10,0"
      assert shown.("gold_view_threshold", 1_000_000) == "1.000.000"
      assert shown.("instrumental_min", 0.6) == "60"
      assert shown.("instrumental_min", 0.125) == "12,5"
      assert Registry.range(Registry.by_param("target_lufs")) == "de -18,0 a -8,0"
      assert Registry.range(Registry.by_param("gold_view_threshold")) == "0 ou mais"
    end
  end

  test "no copy carries an emoji and every value in effect today stays inside its range" do
    for entry <- Registry.all() do
      refute entry.label <> entry.description =~ ~r/[\x{2600}-\x{27BF}\x{1F000}-\x{1FAFF}]/u
      assert {:ok, _} = Registry.parse(entry.key, Registry.display(entry, entry.default))
    end

    # The DJ's stored overrides on 2026-12-07.
    assert {:ok, -10.0} = Registry.parse(:target_lufs, "-10,0")
    assert {:ok, 0.7} = Registry.parse(:gain_tolerance_db, "0,7")
  end

  describe "impact/2" do
    import Beatgrid.Factory

    test "says what a value catches in the library" do
      song = &build(:soundcharts_song, instrumentalness: &1)
      insert(:track, soundcharts_song: song.(0.7), youtube_views: 2_000_000, loudness_lufs: -16.0)
      insert(:track, soundcharts_song: song.(0.2), loudness_lufs: -14.3)
      insert(:track)

      assert Registry.impact(:instrumental_min, 0.6) ==
               {1, "1 de 2 faixas com análise passa; 1 sem análise fica de fora"}

      assert Registry.impact(:gold_view_threshold, 1_000_000) ==
               {1, "1 faixa popular; 2 sem contagem de views"}

      assert Registry.impact(:gain_tolerance_db, 1.0) == {1, "1 faixa na fila do ganho"}
      assert Registry.impact(:gain_tolerance_db, 0.2) == {2, "2 faixas na fila do ganho"}
      assert Registry.impact(:breather_every, 3) == {0, "0 respiros em 0 sets"}

      assert Registry.impact(:breather_gap_s, 4.0) ==
               {nil, "Num set de 40 músicas: 13 respiros, 52,0 s de silêncio"}

      assert Registry.impact(:target_lufs, -10.0) == nil
    end

    test "counts pending suggestions at or above a confidence" do
      for confidence <- [0.9, 0.6, nil] do
        track = insert(:track)

        {:ok, _} =
          Beatgrid.Organization.create_suggestion(%{
            track_id: track.id,
            from_rel_path: track.rel_path,
            to_genre_folder: "mpb",
            source: :claude,
            confidence: confidence
          })
      end

      assert Registry.impact(:auto_file_confidence, 0.8) ==
               {1, "1 de 3 sugestões pendentes tem essa confiança ou mais"}
    end
  end

  describe "consequence/3" do
    import Beatgrid.Factory

    test "is nil when nothing outside the screen changes" do
      assert Registry.consequence(:breather_every, 4, 4) == nil
      assert Registry.consequence(:breather_every, 4, 3) == nil
      assert Registry.consequence(:breather_gap_s, 5.0, 9.0) == nil
      assert Registry.consequence(:instrumental_min, 0.1, 0.9) == nil
      assert Registry.consequence(:gold_view_threshold, 1_000_000, 5) == nil
      assert Registry.consequence(:auto_file_confidence, 0.8, 0.9) == nil
      assert Registry.consequence(:target_lufs, -14.0, -10.0) == nil
    end

    test "names the sets a cadence change moves" do
      {:ok, _} = Beatgrid.Sets.create_filled("Baile", [insert(:track), insert(:track)])

      assert Registry.consequence(:breather_every, 4, 3) =~ "Move os respiros de 1 set salvo"
    end

    test "names the unreviewed moves a lower confidence allows" do
      assert Registry.consequence(:auto_file_confidence, 0.8, 0.6) =~
               "com 60 % de confiança ou mais passam a mover arquivos sem passar pela Revisão"
    end

    test "names the audio files the next gain run would rewrite" do
      insert(:track, loudness_lufs: -14.3, true_peak_dbtp: -6.0)

      assert Registry.consequence(:target_lufs, -14.0, -10.0) =~
               "passa a reescrever 1 arquivo de áudio (hoje 0)"

      assert Registry.consequence(:gain_tolerance_db, 1.0, 0.2) =~ "reescrever 1 arquivo"
      assert Registry.consequence(:gain_tolerance_db, 1.0, 2.0) == nil
    end

    @tag :tmp_dir
    test "names the dumps a lower retention deletes", %{tmp_dir: root} do
      previous = Application.get_env(:beatgrid, :library_root)
      Application.put_env(:beatgrid, :library_root, root)
      on_exit(fn -> Application.put_env(:beatgrid, :library_root, previous) end)

      dir = Path.join([root, "_Backups", "DB"])
      File.mkdir_p!(dir)
      for n <- 1..5, do: File.write!(Path.join(dir, "beatgrid-2026-01-0#{n}-000000.dump"), "x")

      assert Registry.impact(:backup_keep, 14) == {nil, "5 cópias em disco, 0 MB"}

      assert Registry.consequence(:backup_keep, 14, 3) ==
               "Apaga 2 cópias do banco no próximo backup. Ficam as 3 mais recentes."

      assert Registry.consequence(:backup_keep, 14, 5) == nil
    end
  end

  test "override?/1 reflects a stored override, by_param/1 finds entries safely" do
    refute Registry.override?(:target_lufs)

    {:ok, _} = Settings.put(:target_lufs, -12.0)
    assert Registry.override?(:target_lufs)

    assert %{key: :target_lufs} = Registry.by_param("target_lufs")
    assert Registry.by_param("os:cmd") == nil
  end
end

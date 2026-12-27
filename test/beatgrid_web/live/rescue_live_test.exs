defmodule BeatgridWeb.RescueLiveTest do
  # async: false — isolate_library_root swaps a GLOBAL app env (see RescueTest).
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Beatgrid.Factory
  import Mox
  import Phoenix.LiveViewTest

  @moduletag :tmp_dir

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.Library
  alias Beatgrid.Library.Tracks
  alias Beatgrid.Operations
  alias Beatgrid.Playback.QuietMode

  setup :isolate_library_root
  setup :set_mox_global
  setup :verify_on_exit!

  defp root_path(rel), do: Path.join(Library.library_root(), rel)

  test "renders the verdict strip and the empty states", %{conn: conn} do
    insert(:track, status: :present, rel_path: "ok.mp3", integrity_status: :ok)

    {:ok, view, html} = live(conn, ~p"/resgate")

    refute has_element?(view, "nav[aria-label='Categorias de recuperação']")
    assert has_element?(view, "#veredito", "Biblioteca íntegra")
    assert has_element?(view, "#veredito", "íntegra")
    refute has_element?(view, "#veredito", "íntegras")
    refute has_element?(view, "[data-nav-count=resgate]")
    assert html =~ "Recuperação de arquivos"
    assert html =~ "Nenhum arquivo ausente ou corrompido identificado"
    assert html =~ "Quarentena vazia"
  end

  test "only a checked library is called whole", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/resgate")
    assert has_element?(view, "#veredito", "Biblioteca vazia")

    insert(:track, status: :present, rel_path: "ok.mp3", integrity_status: :ok)
    insert(:track, status: :present, rel_path: "nova.mp3", integrity_status: :unchecked)
    {:ok, view, _html} = live(conn, ~p"/resgate")
    assert has_element?(view, "#veredito", "Nenhum defeito até agora")
    assert has_element?(view, "#veredito", "sem verificação")
    refute has_element?(view, "#veredito", "Biblioteca íntegra")
  end

  test "damaged and quarantined rows offer their restores", %{conn: conn} do
    ghost =
      insert(:track,
        status: :present,
        tag_title: "Hora do Adeus",
        rel_path: "Forró/adeus.mp3",
        integrity_status: :missing_file
      )

    backup_rel = Path.join(["_Backups", "Gain", ghost.id, Uniq.UUID.uuid7(), ghost.rel_path])
    File.mkdir_p!(Path.dirname(root_path(backup_rel)))
    File.write!(root_path(backup_rel), "audio")

    {:ok, _op} =
      Operations.record(%{
        track_id: ghost.id,
        kind: :gain,
        status: :applied,
        from: "3.5",
        to: backup_rel,
        batch_id: Uniq.UUID.uuid7()
      })

    quarantined =
      insert(:track,
        status: :quarantined,
        tag_title: "Dupla Esquecida",
        rel_path: "_Quarantine/dupla.mp3"
      )

    {:ok, _op} =
      Operations.record(%{
        track_id: quarantined.id,
        kind: :quarantine,
        status: :applied,
        from: "Forró/dupla.mp3",
        to: quarantined.rel_path,
        batch_id: Uniq.UUID.uuid7()
      })

    {:ok, view, html} = live(conn, ~p"/resgate")

    assert has_element?(
             view,
             "#arquivo-#{ghost.id} a[href='/track/#{ghost.id}?from=rescue']",
             "Hora do Adeus"
           )

    refute has_element?(view, "#quarentena a[href='/dedup']")
    assert html =~ "Arquivo ausente"
    refute html =~ "Nenhum backup disponível"
    assert has_element?(view, "#veredito", "faixa não toca")
    assert has_element?(view, "[data-nav-count=resgate]", "1")
    assert has_element?(view, "#arquivo-#{ghost.id}", "Forró/adeus.mp3")

    assert has_element?(
             view,
             "#arquivo-#{ghost.id} button[phx-click=restore][data-confirm]",
             "Restaurar do backup"
           )

    assert has_element?(
             view,
             "#arquivo-#{ghost.id} audio[preload=none][src='/audio/#{ghost.id}/original']"
           )

    assert html =~ "Restaurar todas com backup (1)"
    assert html =~ "Dupla Esquecida"
    assert html =~ "Forró/dupla.mp3"

    # this quarantined row has NO file on disk — a ghost gets the truth, not a
    # Restaurar button that would fail, and it cannot join a batch
    assert html =~ "Arquivo ausente na quarentena"
    refute has_element?(view, "#arquivo-#{quarantined.id} button[phx-click=arm]")
    refute has_element?(view, "#arquivo-#{quarantined.id} input[type=checkbox]")
  end

  test "a damaged file carries the same name and colour as the health chips", %{conn: conn} do
    corrupt = insert(:track, status: :present, integrity_status: :corrupt)
    missing = insert(:track, status: :present, integrity_status: :missing_file)

    {:ok, view, _html} = live(conn, ~p"/resgate")

    for {track, problem} <- [{corrupt, :corrupt}, {missing, :missing_file}] do
      assert has_element?(
               view,
               "#arquivo-#{track.id} [data-problem=#{problem}][data-severity=blocking]",
               BeatgridWeb.UI.health_label(problem)
             )
    end

    refute render(view) =~ "Áudio corrompido"
    assert has_element?(view, ".beatgrid-shell[data-workspace=viewport] #rescue-workspace")
  end

  test "searching damaged files preserves both lists and excludes the library-wide restore", %{
    conn: conn
  } do
    track =
      insert(:track,
        status: :present,
        tag_title: "Pé de serra",
        tag_artist: "Marinês",
        rel_path: "Baile/marines.mp3",
        integrity_status: :corrupt
      )

    other =
      insert(:track,
        status: :present,
        rel_path: "Outros/bis.mp3",
        integrity_status: :missing_file
      )

    backup = Path.join(["_Backups", "Gain", track.id, "cópia-de-junho", track.rel_path])
    File.mkdir_p!(Path.dirname(root_path(backup)))
    File.write!(root_path(backup), "original")

    {:ok, _} =
      Operations.record(%{
        track_id: track.id,
        kind: :gain,
        status: :applied,
        from: "3.5",
        to: backup,
        batch_id: Uniq.UUID.uuid7()
      })

    quarantine = quarantine_copy("Sina", "Djavan", "_Quarantine/sina.mp3", "MPB/sina.mp3")
    {:ok, view, _} = live(conn, "/resgate?availability=ready&query=Sina")
    assert has_element?(view, "button[phx-click=restore_all]")

    for term <- ["pe de serra", "marines", "baile/", "copia-de-junho"] do
      view |> form("#damaged-search", damaged: term) |> render_change()
      assert has_element?(view, "#arquivo-#{track.id}")
      refute has_element?(view, "#arquivo-#{other.id}")
      assert has_element?(view, "#arquivo-#{quarantine.id}")
      refute has_element?(view, "button[phx-click=restore_all]")
    end

    path = "/resgate?availability=ready&damaged=copia-de-junho&query=Sina"
    assert_patch(view, path)

    {:ok, detail, _} =
      view |> element("#arquivo-#{track.id} a") |> render_click() |> follow_redirect(conn)

    {:ok, back, _} =
      detail |> element("#track-return") |> render_click() |> follow_redirect(conn, path)

    assert has_element?(back, "#damaged-query[value=copia-de-junho]")
    back |> form("#damaged-search", damaged: "inexistente") |> render_change()
    assert has_element?(back, "#damaged-result", "Nenhum arquivo")
    back |> element("#clear-damaged-search") |> render_click()
    assert_patch(back, "/resgate?availability=ready&query=Sina")
    assert has_element?(back, "#arquivo-#{other.id}")
    assert has_element?(back, "button[phx-click=restore_all][data-confirm]")
  end

  test "a quarantined row WITH its file offers the restore and a player that never autoplays",
       %{conn: conn} do
    track = quarantine_copy("Viva", "Artista", "_Quarantine/viva.mp3", "Forró/viva.mp3")

    {:ok, view, html} = live(conn, ~p"/resgate")

    assert has_element?(view, "#arquivo-#{track.id}", "Forró/viva.mp3")
    assert has_element?(view, "#arquivo-#{track.id} button[phx-click=arm]", "Restaurar à origem")

    assert has_element?(
             view,
             "#arquivo-#{track.id} audio[preload=none][src='/audio/#{track.id}']"
           )

    refute has_element?(view, "audio[autoplay]")
    refute html =~ "Arquivo ausente na quarentena"
  end

  test "restoring arms the row with what will happen; Esc cancels, confirming moves", %{
    conn: conn
  } do
    track = quarantine_copy("Sina", "Djavan", "_Quarantine/sina-2.mp3", "MPB/sina.mp3")
    {:ok, view, _} = live(conn, ~p"/resgate")
    row = "#arquivo-#{track.id}"

    refute has_element?(view, "#{row} [data-confirm]")
    refute has_element?(view, "#armed-#{track.id}")
    view |> element("#{row} button[phx-click=arm]") |> render_click()

    assert has_element?(view, "#armed-#{track.id} dd", "_Quarantine/sina-2.mp3")
    assert has_element?(view, "#armed-#{track.id} dd", "MPB/sina.mp3")
    assert has_element?(view, "#armed-#{track.id}", "Volta a aparecer na biblioteca")
    assert File.read!(root_path(track.rel_path)) == "audio"
    refute File.exists?(root_path("MPB/sina.mp3"))

    view |> element("#armed-#{track.id}") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "#armed-#{track.id}")
    assert File.exists?(root_path(track.rel_path))

    view |> element("#{row} button[phx-click=arm]") |> render_click()
    view |> element("#armed-#{track.id} button", "Confirmar restauração") |> render_click()
    assert File.read!(root_path("MPB/sina.mp3")) == "audio"

    # the result stays on the page, with its undo
    assert has_element?(view, "#resolvida-#{track.id}", "MPB/sina.mp3")

    assert has_element?(
             view,
             "#resolvida-#{track.id} a[href='/track/#{track.id}?from=rescue']",
             "Abrir faixa"
           )

    view |> element("#resolvida-#{track.id} button", "Desfazer") |> render_click()
    refute has_element?(view, "#resolvida-#{track.id}")
    assert has_element?(view, row, "MPB/sina.mp3")
    assert Tracks.get(track.id).status == :quarantined
    refute File.exists?(root_path("MPB/sina.mp3"))
  end

  test "identifies the correct quarantine copy by artist, source and destination", %{conn: conn} do
    first =
      quarantine_copy("Águas de Março", "Elis Regina", "_Quarantine/versao-1.mp3", "MPB/elis.mp3")

    second =
      quarantine_copy("Águas de Março", "Tom Jobim", "_Quarantine/versao-2.mp3", "MPB/tom.mp3")

    {:ok, view, _html} = live(conn, ~p"/resgate")

    assert has_element?(
             view,
             "#arquivo-#{first.id} a[href='/track/#{first.id}?from=rescue']",
             "Águas de Março"
           )

    assert has_element?(view, "#arquivo-#{first.id}", "Elis Regina")
    assert has_element?(view, "#arquivo-#{first.id}", "_Quarantine/versao-1.mp3")
    assert has_element?(view, "#arquivo-#{second.id}", "MPB/tom.mp3")

    search_quarantine(view, "aguas de marco")
    assert_patch(view, "/resgate?query=aguas+de+marco")
    assert has_element?(view, "#arquivo-#{first.id}")
    assert has_element?(view, "#arquivo-#{second.id}")

    search_quarantine(view, "tom jobim")
    assert_patch(view, "/resgate?query=tom+jobim")
    refute has_element?(view, "#arquivo-#{first.id}")
    assert has_element?(view, "#arquivo-#{second.id}")

    search_quarantine(view, "versao-2.mp3")
    assert_patch(view, "/resgate?query=versao-2.mp3")
    assert has_element?(view, "#arquivo-#{second.id}")

    restore(view, second)
    refute has_element?(view, "#arquivo-#{second.id}")
    assert has_element?(view, "#quarentena", "Nenhuma faixa corresponde à busca")

    assert File.exists?(root_path("MPB/tom.mp3"))
    assert File.exists?(root_path(first.rel_path))
    refute File.exists?(root_path(second.rel_path))

    search_quarantine(view, "elis.mp3")
    assert_patch(view, "/resgate?query=elis.mp3")
    assert has_element?(view, "#arquivo-#{first.id}")
  end

  test "an occupied origin is announced before the restore, with the real final name", %{
    conn: conn
  } do
    track = quarantine_copy("Forró", "Artista", "_Quarantine/versao.mp3", "Forró/versao.mp3")
    File.write!(root_path("Forró/versao.mp3"), "already there")

    {:ok, view, _html} = live(conn, ~p"/resgate")
    view |> element("#arquivo-#{track.id} button[phx-click=arm]") |> render_click()
    assert has_element?(view, "#armed-#{track.id} dd", "Forró/versao (2).mp3")
    assert has_element?(view, "#armed-#{track.id} .text-amber", "está ocupado")
    view |> element("#armed-#{track.id} button[phx-click=unquarantine]") |> render_click()

    restored = Tracks.get(track.id)
    assert restored.rel_path == "Forró/versao (2).mp3"
    assert restored.status == :present
    assert has_element?(view, "#flash-info", restored.rel_path)
    assert File.read!(root_path("Forró/versao.mp3")) == "already there"
    assert File.read!(root_path(restored.rel_path)) == "audio"
  end

  test "the verdict tabs separate the copies that need a decision", %{conn: conn} do
    playing =
      insert(:track,
        status: :present,
        tag_title: "Flor de Lis",
        norm_title: "flor de lis",
        norm_artist: "djavan",
        rel_path: "MPB/Djavan - Flor de Lis.mp3",
        duration_ms: 223_000,
        bitrate_kbps: 323
      )

    File.mkdir_p!(root_path("MPB"))
    File.write!(root_path(playing.rel_path), "x")

    duplicate =
      quarantine_copy("Flor de Lis", "Djavan", "_Quarantine/flor (2).mp3", "MPB/flor.mp3")

    {:ok, duplicate} = Tracks.update(duplicate, %{duration_ms: 175_000, bitrate_kbps: 131})

    only = quarantine_copy("Ponteio de Viola", "Ton Oliveira", "Forró/ponteio.mp3", "Roots/p.mp3")

    gone = quarantine_copy("Ausente", "Artista", "_Quarantine/ausente.mp3", "Forró/ausente.mp3")
    File.rename!(root_path(gone.rel_path), root_path("fora-do-app.mp3"))
    unknown = quarantine_copy("Sem origem", "Artista", "_Quarantine/orfa.mp3", nil)

    {:ok, view, _html} = live(conn, ~p"/resgate")

    assert has_element?(view, "#veredito", "pedem decisão")
    assert has_element?(view, "#veredito-decide", "2")
    assert has_element?(view, "#veredito-duplicate", "1")
    assert has_element?(view, "#veredito-all[aria-current=true]", "4")

    # the twin sits beside the copy, with what differs
    assert has_element?(
             view,
             "#arquivo-#{duplicate.id} a[href='/track/#{playing.id}?from=rescue']"
           )

    assert has_element?(view, "#arquivo-#{duplicate.id}", "3:43 · 323 kbps")
    assert has_element?(view, "#arquivo-#{duplicate.id} .text-amber", "Duração difere 0:48")
    assert has_element?(view, "#arquivo-#{only.id}", "Única cópia")
    assert has_element?(view, "#arquivo-#{only.id}", "Fora da pasta de quarentena")

    view |> element("#veredito-duplicate") |> render_click()
    assert_patch(view, "/resgate?availability=duplicate")

    assert has_element?(
             view,
             "#arquivo-#{duplicate.id} a[href='/track/#{playing.id}?availability=duplicate&from=rescue']"
           )

    assert has_element?(view, "#arquivo-#{duplicate.id}")
    refute has_element?(view, "#arquivo-#{only.id}")

    view |> element("#veredito-unknown") |> render_click()
    assert_patch(view, "/resgate?availability=unknown")
    assert has_element?(view, "#arquivo-#{unknown.id}", "Origem não registrada")
    refute has_element?(view, "#arquivo-#{gone.id}")

    {:ok, view, _html} = live(conn, "/resgate?availability=missing")
    assert has_element?(view, "#arquivo-#{gone.id}", "Arquivo ausente na quarentena")
    refute has_element?(view, "#arquivo-#{gone.id} button[phx-click=arm]")
    refute has_element?(view, "#arquivo-#{duplicate.id}")
  end

  test "a copy without origin goes to the folder the DJ picks", %{conn: conn} do
    insert(:genre_folder, key: "forro", dir_name: "Forró")
    orphan = quarantine_copy("FESTA DE ADEUS", nil, "_Quarantine/FESTA DE ADEUS.mp3", nil)

    {:ok, view, _html} = live(conn, ~p"/resgate")
    assert has_element?(view, "#restore-to-#{orphan.id} option[value='_Inbox'][selected]")

    view |> form("#restore-to-#{orphan.id}", folder: "Forró") |> render_submit()
    assert has_element?(view, "#armed-#{orphan.id} dd", "Forró/FESTA DE ADEUS.mp3")
    assert Tracks.get(orphan.id).status == :quarantined

    view |> element("#armed-#{orphan.id} button[phx-click=unquarantine]") |> render_click()
    assert %{status: :present, rel_path: "Forró/FESTA DE ADEUS.mp3"} = Tracks.get(orphan.id)
    assert File.exists?(root_path("Forró/FESTA DE ADEUS.mp3"))
  end

  test "a filter cannot silently include hidden copies in a batch restore", %{conn: conn} do
    first = quarantine_copy("Um", "Artista", "_Quarantine/um.mp3", "MPB/um.mp3")
    second = quarantine_copy("Dois", "Artista", "_Quarantine/dois.mp3", "MPB/dois.mp3")
    {:ok, view, _} = live(conn, ~p"/resgate")
    view |> element("#select-visible") |> render_click()
    search_quarantine(view, "dois")
    assert_patch(view, "/resgate?query=dois")
    assert has_element?(view, "#quarantine-batch", "1 fora do filtro")
    assert has_element?(view, "#quarantine-batch button[type=submit][disabled]")

    # A delayed submit and a stale row click must respect the new scope on the server too.
    render_submit(view, "restore_selected", %{})
    render_click(view, "toggle_select", %{"track" => first.id})
    assert has_element?(view, "#quarantine-batch", "1 fora do filtro")
    assert File.exists?(root_path(first.rel_path))
    assert File.exists?(root_path(second.rel_path))

    view |> element("#review-hidden") |> render_click()
    assert_patch(view, "/resgate")

    assert has_element?(
             view,
             "#quarantine-batch button[type=submit]:not([disabled])",
             "Restaurar 2"
           )

    search_quarantine(view, "dois")
    assert_patch(view, "/resgate?query=dois")
    view |> element("#keep-visible") |> render_click()
    assert has_element?(view, "#quarantine-batch button[type=submit]", "Restaurar 1")
    view |> form("#quarantine-batch") |> render_submit()
    assert Tracks.get(first.id).status == :quarantined
    assert File.exists?(root_path(first.rel_path))
    assert Tracks.get(second.id).status == :present
  end

  test "selected copies are restored in one action and a failure stays on its row", %{
    conn: conn
  } do
    insert(:genre_folder, key: "forro", dir_name: "Forró")
    first = quarantine_copy("Um", "Artista", "_Quarantine/um.mp3", "MPB/um.mp3")
    second = quarantine_copy("Dois", "Artista", "_Quarantine/dois.mp3", "MPB/dois.mp3")
    orphan = quarantine_copy("Três", "Artista", "_Quarantine/tres.mp3", nil)

    {:ok, view, _html} = live(conn, ~p"/resgate")
    refute has_element?(view, "#quarantine-batch")

    view |> element("#select-visible") |> render_click()
    assert has_element?(view, "#quarantine-batch button[type=submit]", "Restaurar 3")
    assert has_element?(view, "#quarantine-batch select[name=folder]")

    # the file leaves the quarantine behind the page's back: its restore fails
    File.rename!(root_path(second.rel_path), root_path("fora-do-app.mp3"))
    view |> form("#quarantine-batch", folder: "Forró") |> render_submit()

    assert %{status: :present, rel_path: "MPB/um.mp3"} = Tracks.get(first.id)
    assert %{status: :present, rel_path: "Forró/tres.mp3"} = Tracks.get(orphan.id)
    assert Tracks.get(second.id).status == :quarantined
    assert has_element?(view, "#resolvida-#{first.id}")
    assert has_element?(view, "#resolvida-#{orphan.id} button", "Desfazer")
    assert has_element?(view, "#arquivo-#{second.id} [role=alert]", "Não consegui restaurar")
    refute has_element?(view, "#quarantine-batch")
  end

  describe "comparison with a library copy" do
    setup do
      song = [
        tag_title: "Chuva",
        tag_artist: "Banda",
        norm_title: "chuva",
        norm_artist: "banda",
        beat_times_ms: Enum.map(1..300, &(&1 * 500)),
        duration_ms: 170_000
      ]

      ghost =
        insert(
          :track,
          song ++
            [
              rel_path: "Raiz/Chuva.mp3",
              integrity_status: :missing_file,
              personal_note: "abertura",
              cue_points: [
                %{"type" => "intro", "ms" => 9_000},
                %{"type" => "cue", "ms" => 12_000, "label" => "Virada"}
              ]
            ]
        )

      {:ok, set} = Beatgrid.Sets.create("Sexta")
      {:ok, _} = Beatgrid.Sets.append(set, ghost)
      rel = "_Inbox/Chuva.mp3"
      File.mkdir_p!(Path.dirname(root_path(rel)))
      File.write!(root_path(rel), "audio")
      hash = Library.FileInfo.sha256(root_path(rel))
      copy = insert(:track, song ++ [rel_path: rel, content_sha256: hash, integrity_status: :ok])

      stub(Beatgrid.Audio.Mock, :read_metadata, fn _ ->
        {:ok, %Beatgrid.Audio.Metadata{duration_ms: 170_000}}
      end)

      stub(IntegrityCheckerMock, :check, fn _ -> :ok end)

      %{
        ghost: ghost,
        copy: copy,
        open: "#compare-#{ghost.id}-#{copy.id}",
        event: %{"source" => "library", "track" => ghost.id, "ref" => copy.id}
      }
    end

    test "only the open comparison can apply a swap, and undo returns the same copy", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      assert has_element?(view, "[data-candidate=library]", "Na biblioteca")
      refute has_element?(view, "[data-candidate=library] canvas")
      render_click(view, "adopt", ctx.event)
      assert Tracks.get(ctx.copy.id).status == :present
      view |> element(ctx.open, "Comparar e trocar") |> render_click()

      assert has_element?(view, "[data-swap-panel]", "Parece a mesma gravação")
      assert has_element?(view, "[data-swap-panel]", "Sexta")
      assert has_element?(view, "[data-swap-panel]", "abertura")
      assert has_element?(view, "[data-swap-panel]", "Virada")
      assert has_element?(view, "[data-swap-panel] audio[src='/audio/#{ctx.copy.id}']")

      assert has_element?(
               view,
               "[data-swap-panel] canvas[data-url='/audio/#{ctx.copy.id}/waveform']"
             )

      refute has_element?(
               view,
               "[data-swap-panel] canvas[data-url='/audio/#{ctx.ghost.id}/waveform']"
             )

      view |> element("[data-swap-close]") |> render_click()
      refute has_element?(view, "[data-swap-panel]")
      view |> element(ctx.open) |> render_click()
      view |> element("[data-swap-confirm]", "Trocar pela cópia boa") |> render_click()

      assert Tracks.get(ctx.copy.id).status == :missing
      assert has_element?(view, "#resolvida-#{ctx.ghost.id}", "A cópia assumiu o lugar")
      view |> element("#resolvida-#{ctx.ghost.id} button", "Desfazer") |> render_click()
      assert Tracks.get(ctx.copy.id).status == :present
      assert has_element?(view, ctx.open)
    end

    test "a rescan during confirmation cannot substitute a different copy", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      view |> element(ctx.open) |> render_click()

      # A rescan finishes just after the panel reads the original copy's row.
      # Inject it on the sandbox connection so the race needs no sleeps.
      handler = {__MODULE__, make_ref()}
      opts = {view.pid, handler, ctx.copy, self()}
      :ok = :telemetry.attach(handler, [:beatgrid, :repo, :query], &rescan_copy/4, opts)
      on_exit(fn -> :telemetry.detach(handler) end)

      view |> element("[data-swap-confirm]") |> render_click()
      assert_received :rescanned
      assert Tracks.get(ctx.copy.id).status == :present
      assert Tracks.get(ctx.ghost.id).integrity_status == :missing_file
      assert File.read!(root_path(ctx.copy.rel_path)) == "other"
      refute File.exists?(root_path(ctx.ghost.rel_path))
      assert Operations.list_by(track_id: ctx.ghost.id, kind: :adopt) == []
      assert has_element?(view, "#arquivo-#{ctx.ghost.id}", "esta cópia mudou")
    end

    test "a copy another program tagged is refused once, read again, and then swapped", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      view |> element(ctx.open) |> render_click()
      File.write!(root_path(ctx.copy.rel_path), "tagged elsewhere")
      view |> element("[data-swap-confirm]") |> render_click()
      assert has_element?(view, "#arquivo-#{ctx.ghost.id}", "esta cópia mudou no disco")
      assert Tracks.get(ctx.copy.id).status == :present

      # Its beats are measured again before the two takes can be compared.
      view |> element(ctx.open) |> render_click()
      refute has_element?(view, "[data-swap-confirm]")
      {:ok, _} = Tracks.update(Tracks.get(ctx.copy.id), %{beat_times_ms: ctx.copy.beat_times_ms})
      send(view.pid, :reload_census)
      view |> element("[data-swap-confirm]") |> render_click()
      assert has_element?(view, "#resolvida-#{ctx.ghost.id}", "A cópia assumiu o lugar")
      assert File.read!(root_path(ctx.ghost.rel_path)) == "tagged elsewhere"
    end

    test "a matching grid with a manual mark at the new end cannot be confirmed", ctx do
      cues = [%{"ms" => 169_000, "type" => "cue"}]
      {:ok, _} = Tracks.update(ctx.ghost, %{cue_points: cues})
      {:ok, _} = Tracks.update(ctx.copy, %{duration_ms: 169_000})
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      view |> element(ctx.open) |> render_click()
      assert has_element?(view, "[data-swap-panel]", "marcas manuais")
      refute has_element?(view, "[data-swap-confirm]")
    end

    test "a show starting after comparison blocks forced preview and confirmation", ctx do
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      view |> element(ctx.open) |> render_click()
      :ok = QuietMode.activate()

      try do
        send(view.pid, :show_started)
        assert has_element?(view, "[data-swap-panel]", "Tem música no ar")
        assert has_element?(view, "[data-swap-listen][disabled]")
        refute has_element?(view, "[data-swap-panel] audio")
        assert has_element?(view, "[data-swap-confirm][disabled]")
        render_hook(view, "preview_copy", ctx.event)
        assert_reply view, %{allowed: false}
        render_click(view, "adopt", ctx.event)
        assert Tracks.get(ctx.copy.id).status == :present
      after
        QuietMode.deactivate()
      end

      send(view.pid, {:now_playing, %{track_id: nil, set_id: nil}})
      assert has_element?(view, "[data-swap-confirm]:not([disabled])")
    end

    test "a longer recording can be compared but cannot assume the old marks", ctx do
      {:ok, _} = Tracks.update(ctx.copy, %{duration_ms: 184_000})
      {:ok, view, _} = live(ctx.conn, ~p"/resgate")
      view |> element(ctx.open) |> render_click()
      assert has_element?(view, "[data-swap-panel]", "14 s mais longa")
      refute has_element?(view, "[data-swap-confirm]")
      render_click(view, "adopt", ctx.event)
      assert Tracks.get(ctx.copy.id).status == :present
    end
  end

  defp rescan_copy(_, _, meta, {owner, handler, copy, test}) do
    if self() == owner and meta.source == "tracks" and meta.cast_params == [copy.id] do
      :telemetry.detach(handler)
      path = root_path(copy.rel_path)
      File.write!(path, "other")
      {:ok, _} = Tracks.update(copy, %{content_sha256: Library.FileInfo.sha256(path)})
      send(test, :rescanned)
    end
  end

  describe "a ghost with copies on disk" do
    setup do
      ghost =
        insert(:track,
          status: :present,
          tag_title: "Agora Vou Dançar",
          tag_artist: "Edmilson Sanfoneiro",
          norm_title: "agora vou dancar",
          norm_artist: "edmilson sanfoneiro",
          rel_path: "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.mp3",
          integrity_status: :missing_file,
          file_size_bytes: 5,
          personal_note: "abre o baile"
        )

      twin =
        quarantine_copy(
          "Agora Vou Dançar",
          "Edmilson Sanfoneiro",
          "_Quarantine/Edmilson Sanfoneiro - Agora Vou Dançar.mp3",
          ghost.rel_path
        )

      {:ok, twin} =
        Tracks.update(twin, %{norm_title: "agora vou dancar", norm_artist: "edmilson sanfoneiro"})

      conflict =
        "Forró Roots/Edmilson Sanfoneiro - Agora Vou Dançar.sync-conflict-20260702-073009-OVVAN4O.mp3"

      File.write!(root_path(conflict), "conflict")

      stub(Beatgrid.Audio.Mock, :read_metadata, fn _path ->
        {:ok, %Beatgrid.Audio.Metadata{duration_ms: 200_000}}
      end)

      %{ghost: ghost, twin: twin, conflict: conflict}
    end

    test "both sides of a repair keep the same search on return", %{conn: conn} = ctx do
      {:ok, view, _} = live(conn, "/resgate?availability=fixes&damaged=Agora&query=Edmilson")
      filters = "availability=fixes&damaged=Agora&from=rescue&query=Edmilson"

      for id <- [ctx.ghost.id, ctx.twin.id] do
        assert has_element?(view, "#arquivo-#{ctx.twin.id} a[href='/track/#{id}?#{filters}']")
      end
    end

    test "the card lists every copy and one click repairs the track", %{conn: conn} = ctx do
      stub(IntegrityCheckerMock, :check, fn _path -> :ok end)
      {:ok, view, html} = live(conn, ~p"/resgate")
      card = "#arquivo-#{ctx.ghost.id}"

      refute html =~ "Sem backup"
      assert has_element?(view, "#{card} [data-candidate=quarantine]", ctx.twin.rel_path)
      assert has_element?(view, "#{card} [data-candidate=quarantine]", "mesmo tamanho")
      assert has_element?(view, "#{card} [data-candidate=folder]", "sync-conflict-20260702")
      assert has_element?(view, "#{card} [data-candidate=folder] .text-amber", "tamanho difere")
      assert has_element?(view, "#{card} [data-candidate=folder] audio[preload=none]")
      # the quarantine row says what restoring it would do
      assert has_element?(
               view,
               "#arquivo-#{ctx.twin.id}[data-verdict=fixes]",
               "Usar para consertar"
             )

      assert has_element?(view, "[data-nav-count=resgate]", "1")

      view
      |> element("#{card} [data-candidate=quarantine] button[phx-click=adopt]")
      |> render_click()

      assert [only] = Tracks.list_by(status: :present)
      assert only.id == ctx.ghost.id
      assert only.personal_note == "abre o baile"
      assert File.read!(root_path(ctx.ghost.rel_path)) == "audio"
      assert File.read!(root_path(ctx.conflict)) == "conflict"

      refute has_element?(view, card)
      refute has_element?(view, "[data-nav-count=resgate]")
      assert has_element?(view, "#veredito", "Biblioteca íntegra")
      assert has_element?(view, "#resolvida-#{ctx.ghost.id}", "Consertada")

      view |> element("#resolvida-#{ctx.ghost.id} button", "Desfazer") |> render_click()
      assert has_element?(view, "#{card} [data-candidate=quarantine]", ctx.twin.rel_path)
      assert has_element?(view, "#arquivo-#{ctx.twin.id}[data-verdict=fixes]")
      refute File.exists?(root_path(ctx.ghost.rel_path))
      assert File.read!(root_path(ctx.twin.rel_path)) == "audio"
    end

    test "a receipt in the first tab cannot undo a second adoption of the same bytes",
         %{conn: conn} = ctx do
      stub(IntegrityCheckerMock, :check, fn _path -> :ok end)
      adopt = "#arquivo-#{ctx.ghost.id} [data-candidate=quarantine] button[phx-click=adopt]"
      undo = "#resolvida-#{ctx.ghost.id} button[phx-click=undo]"

      {:ok, first, _} = live(conn, ~p"/resgate")
      first |> element(adopt) |> render_click()
      assert has_element?(first, undo)
      assert {:ok, _} = Beatgrid.Rescue.undo_adoption(Tracks.get(ctx.ghost.id))

      {:ok, second, _} = live(conn, ~p"/resgate")
      second |> element(adopt) |> render_click()
      assert has_element?(second, undo)
      first |> element(undo) |> render_click()
      assert File.read(root_path(ctx.ghost.rel_path)) == {:ok, "audio"}
      refute File.exists?(root_path(ctx.twin.rel_path))

      second |> element(undo) |> render_click()
      assert File.read(root_path(ctx.twin.rel_path)) == {:ok, "audio"}
    end

    test "a damaged copy in the track's place is not announced as a repair",
         %{conn: conn} = ctx do
      stub(IntegrityCheckerMock, :check, fn _path -> {:error, {:corrupt, "Header missing"}} end)
      {:ok, view, _html} = live(conn, ~p"/resgate")

      view
      |> element("#arquivo-#{ctx.ghost.id} [data-candidate=folder] button[phx-click=adopt]")
      |> render_click()

      assert has_element?(view, "#resolvida-#{ctx.ghost.id}", "Ainda danificada")
      refute has_element?(view, "#resolvida-#{ctx.ghost.id}", "Consertada")
    end

    test "confirming the quarantine row repairs the ghost instead of adding a second track",
         %{conn: conn} = ctx do
      stub(IntegrityCheckerMock, :check, fn _path -> :ok end)
      {:ok, view, _html} = live(conn, ~p"/resgate")

      view |> element("#arquivo-#{ctx.twin.id} button[phx-click=arm]") |> render_click()
      assert has_element?(view, "#armed-#{ctx.twin.id}", "Conserta “Agora Vou Dançar”")
      assert has_element?(view, "#armed-#{ctx.twin.id} dd", ctx.ghost.rel_path)
      view |> element("#armed-#{ctx.twin.id} button[phx-click=unquarantine]") |> render_click()

      assert [only] = Tracks.list_by(status: :present)
      assert only.id == ctx.ghost.id
      assert only.rel_path == ctx.ghost.rel_path
    end

    test "a quarantined copy that changed is refused once and says so", %{conn: conn} = ctx do
      stub(IntegrityCheckerMock, :check, fn _path -> :ok end)
      {:ok, _} = Tracks.update(ctx.twin, %{content_sha256: "listed", duration_ms: nil})
      {:ok, view, _html} = live(conn, ~p"/resgate")
      restore = "#armed-#{ctx.twin.id} button[phx-click=unquarantine]"

      view |> element("#arquivo-#{ctx.twin.id} button[phx-click=arm]") |> render_click()
      view |> element(restore) |> render_click()
      assert has_element?(view, "#arquivo-#{ctx.twin.id}", "esta cópia mudou no disco")
      assert Tracks.get(ctx.twin.id).status == :quarantined

      unless has_element?(view, restore),
        do: view |> element("#arquivo-#{ctx.twin.id} button[phx-click=arm]") |> render_click()

      view |> element(restore) |> render_click()
      assert [%{id: id}] = Tracks.list_by(status: :present)
      assert id == ctx.ghost.id
    end

    test "a candidate can be heard; no other file is served", %{conn: conn} = ctx do
      path = ~p"/audio/#{ctx.ghost.id}/candidate"
      assert conn |> get(path, rel: ctx.conflict) |> response(200) == "conflict"
      assert conn |> get(path, rel: ctx.twin.rel_path) |> response(200) == "audio"
      File.write!(root_path("Forró Roots/outra.mp3"), "x")
      assert conn |> get(path, rel: "Forró Roots/outra.mp3") |> response(404)
      assert conn |> get(path, rel: "../segredo.mp3") |> response(404)
    end

    test "listening is off while a set plays", %{conn: conn} = ctx do
      :ok = QuietMode.activate()
      on_exit(fn -> QuietMode.deactivate() end)

      {:ok, view, _html} = live(conn, ~p"/resgate")
      refute has_element?(view, "#arquivo-#{ctx.ghost.id} audio")

      assert has_element?(
               view,
               "#arquivo-#{ctx.ghost.id} button[disabled][title*='set está tocando']"
             )
    end
  end

  test "quarantine filters and track origin survive a direct URL", %{conn: conn} do
    track = quarantine_copy("Sina", "Djavan", "_Quarantine/djavan.mp3", "MPB/djavan.mp3")
    other = quarantine_copy("Sina", "Outro", "_Quarantine/outro.mp3", "MPB/outro.mp3")
    path = "/resgate?availability=only&query=Djavan"

    {:ok, view, _} = live(conn, path)
    assert has_element?(view, "#quarantine-query[value=Djavan]")
    assert has_element?(view, "#veredito-only[aria-current=true]")
    assert has_element?(view, "#arquivo-#{track.id}")
    refute has_element?(view, "#arquivo-#{other.id}")

    origin = "/track/#{track.id}?availability=only&from=rescue&query=Djavan"
    assert has_element?(view, "#arquivo-#{track.id} a[href='#{origin}']")

    {:ok, detail, _} =
      view
      |> element("#arquivo-#{track.id} a[href='#{origin}']")
      |> render_click()
      |> follow_redirect(conn, origin)

    {:ok, returned, _} =
      detail |> element("#track-return") |> render_click() |> follow_redirect(conn, path)

    assert has_element?(returned, "#quarantine-query[value=Djavan]")
    assert has_element?(returned, "#veredito-only[aria-current=true]")
    assert has_element?(returned, "#arquivo-#{track.id}")
    refute has_element?(returned, "#arquivo-#{other.id}")
  end

  test "invalid quarantine URL filters fall back to all copies", %{conn: conn} do
    track = quarantine_copy("Sina", "Djavan", "_Quarantine/djavan.mp3", "MPB/djavan.mp3")
    {:ok, view, _} = live(conn, "/resgate?availability=invalid&query[]=invalid")
    assert has_element?(view, "#quarantine-query[value='']")
    assert has_element?(view, "#veredito-all[aria-current=true]")
    assert has_element?(view, "#arquivo-#{track.id}")
  end

  defp search_quarantine(view, query),
    do: view |> form("#quarantine-search", query: query) |> render_change()

  defp restore(view, track) do
    view |> element("#arquivo-#{track.id} button[phx-click=arm]") |> render_click()
    view |> element("#armed-#{track.id} button[phx-click=unquarantine]") |> render_click()
  end

  defp quarantine_copy(title, artist, path, original) do
    track =
      insert(:track, status: :quarantined, tag_title: title, tag_artist: artist, rel_path: path)

    File.mkdir_p!(Path.dirname(root_path(path)))
    File.write!(root_path(path), "audio")

    if original do
      File.mkdir_p!(Path.dirname(root_path(original)))

      {:ok, _op} =
        Operations.record(%{
          track_id: track.id,
          kind: :quarantine,
          status: :applied,
          from: original,
          to: path,
          batch_id: Uniq.UUID.uuid7()
        })
    end

    track
  end

  test "restore_all queues the restore and reports the worker's result", %{conn: conn} do
    ghost =
      insert(:track, status: :present, rel_path: "Forró/adeus.mp3", integrity_status: :corrupt)

    backup_rel = Path.join(["_Backups", "Gain", ghost.id, Uniq.UUID.uuid7(), ghost.rel_path])
    File.mkdir_p!(Path.dirname(root_path(backup_rel)))
    File.write!(root_path(backup_rel), "audio")

    {:ok, _op} =
      Operations.record(%{
        track_id: ghost.id,
        kind: :gain,
        status: :applied,
        from: "3.5",
        to: backup_rel,
        batch_id: Uniq.UUID.uuid7()
      })

    {:ok, view, _html} = live(conn, ~p"/resgate")

    assert render_click(view, "restore_all", %{}) =~ "Restaurando 1 faixa(s) em segundo plano"
    # nothing was copied inside the LiveView
    refute File.exists?(root_path(ghost.rel_path))

    assert [%{args: %{"track_ids" => ids}}] =
             all_enqueued(worker: Beatgrid.Workers.RestoreBackupsWorker)

    assert ids == [ghost.id]

    assert render_click(view, "restore_all", %{}) =~ "A restauração já está em andamento."

    send(view.pid, {:backups_restored, %{restored: 1, failed: 0}})
    html = render(view)
    assert html =~ "1 faixa(s) restaurada(s) do backup."
    refute html =~ "em andamento"
  end

  test "a restore click says why it left the file alone", %{conn: conn} do
    stub(IntegrityCheckerMock, :check, fn path ->
      if File.read!(path) =~ "damaged", do: {:error, {:corrupt, "Header missing"}}, else: :ok
    end)

    [healed, stuck] =
      for {rel, current, backup} <- [
            {"Forró/voltou.mp3", "put back by hand", "backup"},
            {"Forró/ruim.mp3", "damaged", "damaged backup"}
          ] do
        track = insert(:track, rel_path: rel, integrity_status: :corrupt)
        backup_rel = Path.join(["_Backups", "Gain", track.id, rel])

        for {path, bytes} <- [{rel, current}, {backup_rel, backup}] do
          File.mkdir_p!(Path.dirname(root_path(path)))
          File.write!(root_path(path), bytes)
        end

        {:ok, _op} =
          Operations.record(%{
            track_id: track.id,
            kind: :gain,
            from: "3.5",
            to: backup_rel,
            batch_id: Uniq.UUID.uuid7()
          })

        track
      end

    {:ok, view, _html} = live(conn, ~p"/resgate")

    html = view |> element("#arquivo-#{healed.id} button[phx-click=restore]") |> render_click()
    assert html =~ "O arquivo no disco está íntegro. Nada foi trocado."
    refute has_element?(view, "#arquivo-#{healed.id}")
    assert File.read!(root_path(healed.rel_path)) == "put back by hand"

    view |> element("#arquivo-#{stuck.id} button[phx-click=restore]") |> render_click()
    assert has_element?(view, "#arquivo-#{stuck.id}", "O backup também está danificado.")
    assert File.read!(root_path(stuck.rel_path)) == "damaged"
  end

  test "a burst of integrity verdicts reloads the census once", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/resgate")
    refute html =~ "Hora do Adeus"

    ghost =
      insert(:track,
        status: :present,
        tag_title: "Hora do Adeus",
        rel_path: "Forró/adeus.mp3",
        integrity_status: :missing_file
      )

    timer = fn -> :sys.get_state(view.pid).socket.assigns.census_timer end

    send(view.pid, {:integrity_checked, ghost.id})
    first = timer.()
    assert is_reference(first)

    send(view.pid, {:integrity_checked, ghost.id})
    assert timer.() == first

    send(view.pid, :reload_census)
    assert render(view) =~ "Hora do Adeus"
    assert timer.() == nil
  end

  test "check_all shows progress until every queued track has a verdict", %{conn: conn} do
    a = insert(:track, status: :present, rel_path: "a.mp3")
    b = insert(:track, status: :present, rel_path: "b.mp3")

    {:ok, view, _html} = live(conn, ~p"/resgate")

    assert render_click(view, "check_all", %{}) =~ "Verificando"
    assert has_element?(view, "#veredito [role=status]", "0 de 2")
    assert has_element?(view, "#veredito progress[max='2'][value='0']")
    assert has_element?(view, "#veredito button[disabled]", "Verificando…")

    now = DateTime.truncate(DateTime.utc_now(), :second)
    {:ok, _} = Tracks.update(a, %{integrity_status: :ok, integrity_checked_at: now})
    send(view.pid, :reload_census)
    assert has_element?(view, "#veredito [role=status]", "1 de 2")

    {:ok, _} = Tracks.update(b, %{integrity_status: :ok, integrity_checked_at: now})
    send(view.pid, :reload_census)
    assert render(view) =~ "Verificação concluída: 2 faixa(s)"
    refute has_element?(view, "#veredito progress")
    assert has_element?(view, "#veredito", "verificada em")

    # the jobs are still queued: asking again enqueues nothing and says so
    assert render_click(view, "check_all", %{}) =~
             "Nenhuma faixa nova entrou na fila de verificação."
  end

  test "a check that stops reporting frees the button and says where it stopped", %{conn: conn} do
    insert(:track, status: :present, rel_path: "a.mp3")
    {:ok, view, _html} = live(conn, ~p"/resgate")
    render_click(view, "check_all", %{})

    %{started_at: started_at} = :sys.get_state(view.pid).socket.assigns.check
    send(view.pid, {:check_idle, started_at})

    assert render(view) =~ "A verificação parou em 0 de 1"
    assert has_element?(view, "#veredito button:not([disabled])", "Verificar biblioteca")
  end
end

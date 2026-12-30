defmodule BeatgridWeb.DedupLiveTest do
  # async: false — the resolve flow touches disk and overrides :library_root, and
  # the scan enqueues an Oban job we assert on.
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Dedup
  alias Beatgrid.Library.{Normalize, Tracks}
  alias Beatgrid.Workers.DedupWorker

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
      File.mkdir_p!(Path.join(root, "_Quarantine"))
    end

    :ok
  end

  # An exact-hash duplicate pair (a + b), both present on disk under MPB/.
  defp exact_pair(root) do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    File.mkdir_p!(Path.join(root, "MPB"))
    File.write!(Path.join(root, "MPB/a.mp3"), "x")
    File.write!(Path.join(root, "MPB/b.mp3"), "x")

    keep =
      insert(:track,
        status: :present,
        content_sha256: "h",
        bitrate_kbps: 320,
        genre_folder: "mpb",
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "MPB/a.mp3",
        filename: "a.mp3"
      )

    dup =
      insert(:track,
        status: :present,
        content_sha256: "h",
        bitrate_kbps: 128,
        genre_folder: "mpb",
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "MPB/b.mp3",
        filename: "b.mp3"
      )

    {:ok, _} = Dedup.detect()
    [g] = Dedup.list_pending()
    %{group: g, keep: keep, dup: dup}
  end

  # Moving files takes two steps on the page: ask, then confirm.
  defp resolve_confirmed(view, group_id) do
    button = "button[data-dedup-primary][phx-value-group='#{group_id}']"
    view |> element(button) |> render_click()
    assert has_element?(view, "#dedup-confirm-#{group_id}")
    view |> element(button) |> render_click()
  end

  test "renders the nav item and an empty state when nothing is pending", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/dedup")

    assert html =~ "Duplicatas"
    assert has_element?(view, "#dedup-scan-status", "Nenhuma busca registrada")
    assert has_element?(view, "#dedup-empty [role=status]", "Nenhuma faixa na biblioteca")
    refute has_element?(view, "[aria-label='Filtrar por tipo']")
  end

  test "the empty queue offers one scan control and links to quarantine recovery", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/dedup")
    assert length(:binary.matches(html, ~s(phx-click="scan"))) == 1

    assert has_element?(
             view,
             "#dedup-empty a[href='/resgate#quarentena']",
             "Recuperar cópias da quarentena"
           )

    refute has_element?(view, "#dedup-empty [role=status] a")
  end

  @tag :tmp_dir
  test "a missing member with curation points to its repair", %{conn: conn, tmp_dir: root} do
    %{dup: copy} = exact_pair(root)
    {:ok, _} = Tracks.update(copy, %{personal_note: "abertura", integrity_status: :missing_file})
    {:ok, view, _} = live(conn, ~p"/dedup")
    assert has_element?(view, "a[href='/resgate#arquivo-#{copy.id}']", "Trocar em Recuperação")
  end

  @tag :tmp_dir
  test "renders a pending group card with its members and match tag", %{conn: conn, tmp_dir: root} do
    %{group: group, keep: keep, dup: dup} = exact_pair(root)

    {:ok, view, html} = live(conn, ~p"/dedup")

    assert html =~ "Duplicatas"
    assert html =~ "· 1 grupo"

    assert has_element?(
             view,
             "[aria-label='Filtrar por tipo'] button[aria-pressed=true]",
             "Todas"
           )

    assert has_element?(view, "a[href='/resgate#quarentena']", "Recuperar cópias da quarentena")
    refute has_element?(view, "#dedup-empty")
    # the exact-hash match reads as "exata"
    assert html =~ "exata"
    # both members shown (artist — title)
    assert html =~ "Djavan"
    assert html =~ "Sina"
    assert has_element?(view, "#copy-#{keep.id} a[href='/track/#{keep.id}?from=dedup']", "a.mp3")
    assert has_element?(view, "#copy-#{dup.id} a[href='/track/#{dup.id}?from=dedup']", "b.mp3")
    # A DJ must be able to identify the specific recording and its file, even when
    # the artist/title match exactly.
    assert has_element?(view, "#copy-#{keep.id}", "MPB/a.mp3")
    assert has_element?(view, "#copy-#{dup.id}", "MPB/b.mp3")
    # One row per measure, one column per copy; the better value says so in text.
    assert has_element?(view, "tr[data-quality=different] td:nth-of-type(1)", "320 kbps")
    assert has_element?(view, "tr[data-quality=different] td:nth-of-type(1)", "▲ melhor")
    assert has_element?(view, "tr[data-quality=different] td:nth-of-type(2)", "128 kbps")
    refute has_element?(view, "tr[data-quality=different] td:nth-of-type(2)", "▲ melhor")
    assert html =~ "Recomendada: arquivada em MPB, 320 kbps"

    assert has_element?(
             view,
             "#copy-#{keep.id} input[type=radio][name='keeper-#{group.id}'][checked]"
           )

    assert has_element?(view, "#copy-#{dup.id} input[type=radio][name='keeper-#{group.id}']")
    refute has_element?(view, "#copy-#{dup.id} input[checked]")
    assert has_element?(view, "footer p", "1 cópia será mantida")

    assert has_element?(view, "button[phx-click=resolve]", "Manter e mover 1")
    refute has_element?(view, "button[data-confirm]")
    assert has_element?(view, "#copy-#{keep.id}[data-chosen]", "Manter esta")
    assert has_element?(view, "tr td:nth-of-type(1)", "Fica na biblioteca")
    assert has_element?(view, "tr td:nth-of-type(2)", "Vai para a quarentena")
  end

  @tag :tmp_dir
  test "compares only differing measures within the group without changing its keeper", %{
    conn: conn,
    tmp_dir: root
  } do
    %{group: group, keep: keep, dup: dup} = exact_pair(root)
    {:ok, view, _html} = live(conn, ~p"/dedup")
    card = "#dedup-group-#{group.id}"
    assert has_element?(view, "#{card} input[type=checkbox][aria-controls]")

    # Equal rows start collapsed: the checkbox is on until the DJ asks for all.
    assert has_element?(view, "#{card} input.quality-diff-toggle[checked]")
    assert has_element?(view, "#{card} tr[data-quality=different] th", "Bitrate")
    assert has_element?(view, "#{card} tr[data-quality=equal] th", "Pasta")
    assert has_element?(view, "#{card} tr[data-quality=different] th", "Destino")
    assert is_binary(keep.id) and is_binary(dup.id)

    assert has_element?(view, "#{card} input[type=radio][checked][id='keeper-#{keep.id}']")
  end

  test "identical filenames are distinguishable and the confirmation names the selected path", %{
    conn: conn
  } do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")

    keep =
      insert(:track,
        content_sha256: "same",
        bitrate_kbps: 320,
        genre_folder: "mpb",
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "MPB/Sina.mp3",
        filename: "Sina.mp3"
      )

    dup =
      insert(:track,
        content_sha256: "same",
        bitrate_kbps: 128,
        tag_artist: "Djavan",
        tag_title: "Sina",
        rel_path: "_Inbox/Sina.mp3",
        filename: "Sina.mp3"
      )

    {:ok, _} = Dedup.detect()
    [g] = Dedup.list_pending()
    {:ok, view, _html} = live(conn, ~p"/dedup")

    assert has_element?(
             view,
             "#copy-#{keep.id} input[type=radio][aria-label='Manter esta cópia: MPB/Sina.mp3']"
           )

    assert has_element?(
             view,
             "#copy-#{dup.id} input[type=radio][aria-label='Manter esta cópia: _Inbox/Sina.mp3']"
           )

    assert has_element?(view, "#copy-#{keep.id}", "Recomendada")

    view |> element("button[phx-click=resolve][phx-value-track='#{keep.id}']") |> render_click()
    assert has_element?(view, "#dedup-confirm-#{g.id}", "MPB/Sina.mp3")

    # Another choice withdraws the confirmation: it described the previous keeper.
    view |> element("#copy-#{dup.id} input[type=radio]") |> render_click()
    refute has_element?(view, "#dedup-confirm-#{g.id}")
    assert has_element?(view, "#copy-#{keep.id}", "Recomendada")
    assert has_element?(view, "tr td:nth-of-type(1)", "Vai para a quarentena")

    view |> element("button[phx-click=resolve][phx-value-track='#{dup.id}']") |> render_click()
    assert has_element?(view, "#dedup-confirm-#{g.id}", "_Inbox/Sina.mp3")

    html = render_click(view, "resolve", %{"group" => g.id, "track" => keep.id})
    assert html =~ "A seleção mudou"
    assert Dedup.get_group(g.id).status == :pending
    assert Tracks.get(keep.id).status == :present
    assert Tracks.get(dup.id).status == :present
    assert has_element?(view, "#copy-#{dup.id} input[checked]")
  end

  test "a changed recording invalidates the previous quarantine preview", %{conn: conn} do
    keep = insert(:track, norm_artist: "djavan", norm_title: "sina", bitrate_kbps: 320)
    dup = insert(:track, norm_artist: "djavan", norm_title: "sina", bitrate_kbps: 128)
    {:ok, _} = Dedup.detect()
    [g] = Dedup.list_pending()
    {:ok, view, _html} = live(conn, ~p"/dedup")
    assert has_element?(view, "tr td", "Vai para a quarentena")
    assert {:ok, _} = Tracks.update(dup, %{tag_isrc: "BRBBB0000002"})

    html = render_click(view, "resolve", %{"group" => g.id, "track" => keep.id})
    assert html =~ "A seleção mudou"
    assert Dedup.get_group(g.id).status == :pending
    assert has_element?(view, "tr td", "Manter · ISRC diferente")
  end

  test "closing a different group preserves the user's in-progress keeper choice", %{conn: conn} do
    keep = insert(:track, content_sha256: "first", bitrate_kbps: 320)
    dup = insert(:track, content_sha256: "first", bitrate_kbps: 128)
    insert(:track, content_sha256: "second")
    insert(:track, content_sha256: "second")
    {:ok, _} = Dedup.detect()
    groups = Dedup.list_pending()
    first = Enum.find(groups, &(&1.signature == "first"))
    second = Enum.find(groups, &(&1.signature == "second"))
    {:ok, view, _html} = live(conn, ~p"/dedup")

    view |> element("#copy-#{dup.id} input[type=radio]") |> render_click()
    view |> element("button[phx-click=ignore][phx-value-group='#{second.id}']") |> render_click()
    assert has_element?(view, "#copy-#{dup.id} input[checked]")
    refute has_element?(view, "#copy-#{keep.id} input[checked]")

    assert has_element?(
             view,
             "button[phx-click=resolve][phx-value-group='#{first.id}'][phx-value-track='#{dup.id}']"
           )
  end

  test "distinct ISRCs explain why both copies stay, without a redundant move action", %{
    conn: conn
  } do
    first = insert(:track, norm_artist: "djavan", norm_title: "sina", tag_isrc: "BRAAA0000001")
    second = insert(:track, norm_artist: "djavan", norm_title: "sina", tag_isrc: "BRBBB0000002")
    {:ok, _} = Dedup.detect()
    {:ok, view, _html} = live(conn, ~p"/dedup")
    assert has_element?(view, "tr td:nth-of-type(1)", "BRAAA0000001")
    assert has_element?(view, "tr td:nth-of-type(2)", "BRBBB0000002")
    assert is_binary(first.id) and is_binary(second.id)
    assert has_element?(view, "footer p", "2 cópias serão mantidas")
    assert has_element?(view, "button[phx-click=resolve]", "Encerrar grupo sem mover arquivos")
    refute has_element?(view, "button[phx-click=ignore]")
    refute has_element?(view, "#dedup-batch")
  end

  @tag :tmp_dir
  test "cada membro tem play na capa (cover_play) pra ouvir e comparar as versões", %{
    conn: conn,
    tmp_dir: root
  } do
    %{keep: keep, dup: dup} = exact_pair(root)

    {:ok, _view, html} = live(conn, ~p"/dedup")

    assert html =~ "beatgrid:play"
    assert html =~ "/audio/#{keep.id}"
    assert html =~ "/audio/#{dup.id}"
  end

  test "Procurar duplicatas enqueues a DedupWorker and shows the scanning label", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dedup")

    html = view |> element("header button[phx-click=scan]") |> render_click()

    assert [_job] = all_enqueued(worker: DedupWorker)
    assert html =~ "Procurando"
  end

  test "a failed search releases the button and says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/dedup")
    view |> element("header button[phx-click=scan]") |> render_click()

    send(view.pid, {:dedup_progress, %{status: :failed, batch_id: "b1"}})
    html = render(view)

    assert html =~ "A busca por duplicatas falhou"
    refute html =~ "Procurando"
    refute has_element?(view, "header button[phx-click=scan][disabled]")
  end

  @tag :tmp_dir
  test "replaying the request to preview a move cannot confirm it", %{conn: conn, tmp_dir: root} do
    %{group: group, keep: keep, dup: dup} = exact_pair(root)
    {:ok, view, _} = live(conn, ~p"/dedup")
    request = %{"group" => group.id, "track" => keep.id}

    for _ <- 1..2, do: render_click(view, "resolve", request)
    assert has_element?(view, "#dedup-confirm-#{group.id}")
    assert Tracks.get(dup.id).status == :present

    view |> element("button[phx-click=cancel_confirm]") |> render_click()
    for _ <- 1..2, do: render_click(view, "resolve_batch", %{})
    assert has_element?(view, "#dedup-batch-confirm")
    assert Tracks.get(dup.id).status == :present
  end

  @tag :tmp_dir
  test "Manter selecionada + quarentenar quarantines the non-keeper and toasts", %{
    conn: conn,
    tmp_dir: root
  } do
    %{group: g, dup: dup} = exact_pair(root)

    {:ok, view, _html} = live(conn, ~p"/dedup")

    # The first click only asks, on the page: nothing moves yet.
    view |> element("button[phx-click=resolve][phx-value-group='#{g.id}']") |> render_click()
    assert has_element?(view, "#dedup-confirm-#{g.id}", "MPB/a.mp3")
    assert has_element?(view, "button[phx-click=confirm_group]", "Confirmar e mover 1")
    assert Tracks.get(dup.id).status == :present

    view |> element("button[phx-click=cancel_confirm]") |> render_click()
    refute has_element?(view, "#dedup-confirm-#{g.id}")
    assert Tracks.get(dup.id).status == :present

    html = resolve_confirmed(view, g.id)

    assert Tracks.get(dup.id).status == :quarantined
    assert File.exists?(Path.join(root, "_Quarantine/b.mp3"))
    assert Dedup.get_group(g.id).status == :resolved
    # the undo toast appears
    assert html =~ "Desfazer"
    # the group leaves the pending list, so the empty state shows
    assert has_element?(view, "#dedup-empty")
  end

  @tag :tmp_dir
  test "switching the keeper radio keeps the chosen copy and quarantines the default", %{
    conn: conn,
    tmp_dir: root
  } do
    # The 320 kbps copy (keep) is the suggested keeper; switch to the 128 kbps one.
    %{group: g, keep: keep, dup: dup} = exact_pair(root)

    {:ok, view, _html} = live(conn, ~p"/dedup")

    view
    |> element(
      "input[phx-click=pick_keeper][phx-value-group='#{g.id}'][phx-value-track='#{dup.id}']"
    )
    |> render_click()

    assert has_element?(view, "#copy-#{dup.id} input[checked]")
    refute has_element?(view, "#copy-#{keep.id} input[checked]")
    assert has_element?(view, "#copy-#{dup.id}[data-chosen]")
    assert has_element?(view, "tr td:nth-of-type(1)", "Vai para a quarentena")
    assert Tracks.get(keep.id).status == :present

    resolve_confirmed(view, g.id)

    # the chosen copy (dup) stays; the previously-suggested keeper is quarantined
    assert Tracks.get(dup.id).status == :present
    assert Tracks.get(keep.id).status == :quarantined
    assert Dedup.get_group(g.id).keeper_track_id == dup.id
  end

  @tag :tmp_dir
  test "Ignorar resolves the group without quarantining", %{conn: conn, tmp_dir: root} do
    %{group: g, keep: keep, dup: dup} = exact_pair(root)

    {:ok, view, _html} = live(conn, ~p"/dedup")

    view
    |> element("button[phx-click=ignore][phx-value-group='#{g.id}']")
    |> render_click()

    assert Dedup.get_group(g.id).status == :resolved
    assert Tracks.get(keep.id).status == :present
    assert Tracks.get(dup.id).status == :present
  end

  @tag :tmp_dir
  test "partial quarantine reports the actual moves and permits undo of its batch", %{
    conn: conn,
    tmp_dir: root
  } do
    %{keep: keep, dup: dup} = exact_pair(root)

    missing =
      insert(:track, content_sha256: "h", rel_path: "MPB/missing.mp3", filename: "missing.mp3")

    {:ok, _} = Dedup.detect()
    [g] = Dedup.list_pending()
    {:ok, view, _html} = live(conn, ~p"/dedup")

    html = resolve_confirmed(view, g.id)

    assert html =~ "1 cópia movida"
    assert html =~ "1 falha"
    assert html =~ "MPB/missing.mp3"
    assert Dedup.get_group(g.id).status == :pending
    assert has_element?(view, "#copy-#{dup.id} input[type=radio][disabled]")
    assert has_element?(view, "tr td", "Já na quarentena")
    assert has_element?(view, "#copy-#{keep.id} input[checked]")
    assert Tracks.get(dup.id).status == :quarantined
    assert Tracks.get(missing.id).status == :present

    view |> element("button[phx-click=undo]") |> render_click()
    assert Tracks.get(dup.id).status == :present
    assert has_element?(view, "#copy-#{dup.id} input[type=radio]")
    refute has_element?(view, "#copy-#{dup.id} input[type=radio][disabled]")
  end

  @tag :tmp_dir
  test "mixed restoration keeps the failed batch retryable until every copy is recovered", %{
    conn: conn,
    tmp_dir: root
  } do
    %{keep: keep, dup: dup} = exact_pair(root)
    File.write!(Path.join(root, "MPB/c.mp3"), "x")
    third = insert(:track, content_sha256: "h", rel_path: "MPB/c.mp3", filename: "c.mp3")
    {:ok, _} = Dedup.detect()
    [g] = Dedup.list_pending()
    {:ok, view, _html} = live(conn, ~p"/dedup")
    resolve_confirmed(view, g.id)
    assert Tracks.get(keep.id).status == :present
    assert Tracks.get(dup.id).status == :quarantined
    assert Tracks.get(third.id).status == :quarantined

    File.rename!(
      Path.join(root, "_Quarantine/c.mp3"),
      Path.join(root, "c-temporarily-missing.mp3")
    )

    html = view |> element("button[phx-click=undo]") |> render_click()
    assert html =~ "1 restaurada"
    assert html =~ "1 falha"
    assert has_element?(view, "button[phx-click=undo]", "Tentar desfazer novamente")
    assert Dedup.get_group(g.id).status == :resolved
    assert Tracks.get(dup.id).status == :present
    assert Tracks.get(third.id).status == :quarantined

    assert [%{status: :applied, error: error}] =
             Beatgrid.Operations.list_by(track_id: third.id, kind: :quarantine)

    assert error =~ "source_missing"

    File.rename!(
      Path.join(root, "c-temporarily-missing.mp3"),
      Path.join(root, "_Quarantine/c.mp3")
    )

    view |> element("button[phx-click=undo]") |> render_click()
    assert Tracks.get(third.id).status == :present
    assert Tracks.get(third.id).rel_path == "MPB/c.mp3"
    assert Dedup.get_group(g.id).status == :pending

    assert [%{status: :undone, error: nil}] =
             Beatgrid.Operations.list_by(track_id: third.id, kind: :quarantine)
  end

  @tag :tmp_dir
  test "Desfazer restores the quarantined track and re-opens the group", %{
    conn: conn,
    tmp_dir: root
  } do
    %{group: g, dup: dup} = exact_pair(root)

    {:ok, view, _html} = live(conn, ~p"/dedup")

    resolve_confirmed(view, g.id)

    assert Tracks.get(dup.id).status == :quarantined

    html = view |> element("button[phx-click=undo]") |> render_click()

    assert Tracks.get(dup.id).status == :present
    assert File.exists?(Path.join(root, "MPB/b.mp3"))
    assert Dedup.get_group(g.id).status == :pending
    # the group is pending again, so the card is back (and the toast is gone)
    assert html =~ "exata"
    refute html =~ "Desfazer"
  end

  @tag :tmp_dir
  test "a done dedup_progress event reloads the groups", %{conn: conn, tmp_dir: root} do
    {:ok, view, _html} = live(conn, ~p"/dedup")
    assert has_element?(view, "#dedup-empty")

    # create a pair, then simulate the worker finishing its scan
    exact_pair(root)
    send(view.pid, {:dedup_progress, %{status: :done, batch_id: "b1", groups: 1}})

    html = render(view)
    assert html =~ "· 1 grupo"
    assert html =~ "exata"
    refute html =~ "Procurando"
  end

  describe "copies with a different or missing artist" do
    setup do
      library =
        insert(:track,
          tag_artist: "Edson Duarte",
          norm_artist: "edson duarte",
          tag_title: "Chá de Aroeira",
          norm_title: "cha de aroeira",
          duration_ms: 154_000,
          bitrate_kbps: 325,
          rel_path: "Forró Roots/Edson Duarte - Chá de Aroeira.mp3"
        )

      inbox =
        insert(:track,
          tag_title: "Chá de Aroeira",
          norm_title: "cha de aroeira",
          duration_ms: 154_300,
          bitrate_kbps: 102,
          rel_path: "_Inbox/A6_Q8dEYhX4.mp3"
        )

      {:ok, _} = Dedup.detect()
      [group] = Dedup.list_pending()
      %{group: group, library: library, inbox: inbox}
    end

    test "the group names its match, the divergence and the title once", %{
      conn: conn,
      group: group
    } do
      {:ok, view, _html} = live(conn, ~p"/dedup")
      card = "#dedup-group-#{group.id}"

      assert has_element?(view, "#{card} h2", "Chá de Aroeira")
      refute has_element?(view, "#{card} h2", "Edson Duarte")
      assert has_element?(view, "#{card} header", "mesmo título e duração")
      assert has_element?(view, "#{card} header", "Artista vazio em 1 cópia")
      # The disagreement is a row of the comparison, not a repeated heading.
      assert has_element?(view, "#{card} tr[data-quality=different] th", "Artista")
      # Title + duration alone also matches a re-recording: never a batch item.
      refute has_element?(view, "#dedup-batch")
    end

    test "type chips count each match and narrow the list", %{conn: conn, group: group} do
      insert(:track, content_sha256: "same")
      insert(:track, content_sha256: "same")
      {:ok, _} = Dedup.detect()
      [exact] = Enum.filter(Dedup.list_pending(), &(&1.match_type == :exact_hash))
      [group] = Enum.filter(Dedup.list_pending(), &(&1.signature == group.signature))
      {:ok, view, _html} = live(conn, ~p"/dedup")

      assert has_element?(view, "button[phx-value-type=title_duration]", "1")
      assert has_element?(view, "button[phx-value-type=fuzzy_meta][disabled]", "0")

      view |> element("button[phx-value-type=title_duration]") |> render_click()
      assert has_element?(view, "#dedup-group-#{group.id}")
      refute has_element?(view, "#dedup-group-#{exact.id}")
      assert has_element?(view, "button[phx-value-type=title_duration][aria-pressed=true]")

      view |> element("button[phx-value-type=all]") |> render_click()
      assert has_element?(view, "#dedup-group-#{exact.id}")
    end

    test "the set a copy plays in is named in its column", %{conn: conn, inbox: inbox} do
      {:ok, set} = Beatgrid.Sets.create("Baile de sábado")
      {:ok, _} = Beatgrid.Sets.append(set, inbox)
      {:ok, view, _html} = live(conn, ~p"/dedup")

      assert has_element?(view, "tr[data-quality=different] td:nth-of-type(2)", "Baile de sábado")
      assert has_element?(view, "tr[data-quality=different] td:nth-of-type(2)", "▲ melhor")
    end
  end

  describe "when the library was last compared" do
    setup do
      on_exit(fn -> Beatgrid.Settings.invalidate() end)
    end

    test "a search older than the newest tracks says how many arrived since", %{conn: conn} do
      insert(:track, content_sha256: "old")
      assert :ok = perform_job(DedupWorker, %{})
      later = DateTime.add(DateTime.utc_now(), 3600) |> DateTime.truncate(:second)
      insert(:track, content_sha256: "new-1", inserted_at: later)
      insert(:track, content_sha256: "new-2", inserted_at: later)

      {:ok, view, _html} = live(conn, ~p"/dedup")

      assert has_element?(view, "#dedup-scan-status", "desatualizada")
      assert has_element?(view, "#dedup-scan-status", "2 faixas entraram depois")
      assert has_element?(view, "#dedup-scan-status time[datetime]")
      assert has_element?(view, "#dedup-empty", "2 faixas ainda não foram comparadas.")
      assert has_element?(view, "#dedup-empty", "A busca compara 3 faixas presentes")

      view |> element("#dedup-empty button[phx-click=scan]") |> render_click()
      assert [_job] = all_enqueued(worker: DedupWorker)
      assert has_element?(view, "#dedup-scan-status", "Comparando 3 faixas")
    end

    test "a fresh search with nothing found says which search found nothing", %{conn: conn} do
      insert(:track, content_sha256: "only")
      {:ok, view, _html} = live(conn, ~p"/dedup")
      assert has_element?(view, "#dedup-scan-status", "Nenhuma busca registrada")

      assert :ok = perform_job(DedupWorker, %{})

      assert has_element?(view, "#dedup-scan-status", "faixa comparada")

      assert has_element?(view, "#dedup-empty", "Nenhuma duplicata na busca de")
      refute has_element?(view, "#dedup-scan-status", "desatualizada")
      refute has_element?(view, "#dedup-empty button[phx-click=scan]")
    end
  end

  describe "obvious groups in one batch" do
    @tag :tmp_dir
    test "one confirmation lists the files, one undo brings them all back", %{
      conn: conn,
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "MPB"))

      losers =
        for n <- 1..2 do
          File.write!(Path.join(root, "MPB/k#{n}.mp3"), "x#{n}")
          File.write!(Path.join(root, "MPB/o#{n}.mp3"), "x#{n}")
          attrs = [content_sha256: "h#{n}", genre_folder: "mpb"]

          insert(
            :track,
            attrs ++ [bitrate_kbps: 320, rel_path: "MPB/k#{n}.mp3", filename: "k#{n}.mp3"]
          )

          insert(
            :track,
            attrs ++ [bitrate_kbps: 128, rel_path: "MPB/o#{n}.mp3", filename: "o#{n}.mp3"]
          )
        end

      # The copy that would leave carries his rating: a decision, not a batch item.
      insert(:track,
        content_sha256: "h3",
        bitrate_kbps: 320,
        rel_path: "MPB/k3.mp3",
        genre_folder: "mpb"
      )

      rated =
        insert(:track,
          content_sha256: "h3",
          bitrate_kbps: 128,
          rating: 9,
          rel_path: "MPB/o3.mp3",
          genre_folder: "mpb"
        )

      {:ok, _} = Dedup.detect()

      {:ok, view, _html} = live(conn, ~p"/dedup")
      assert has_element?(view, "#dedup-batch", "2 de 3 grupos são óbvios.")

      view |> element("#dedup-batch button[phx-click=filter]") |> render_click()
      refute has_element?(view, "#copy-#{rated.id}")

      view |> element("#dedup-batch button[phx-click=resolve_batch]") |> render_click()
      assert has_element?(view, "#dedup-batch-confirm", "Mover 2 cópias")
      assert has_element?(view, "#dedup-batch-confirm li", "MPB/k1.mp3")
      assert has_element?(view, "#dedup-batch-confirm li", "MPB/o2.mp3")
      refute has_element?(view, "#dedup-batch-confirm li", "MPB/o3.mp3")
      assert Enum.all?(losers, &(Tracks.get(&1.id).status == :present))

      html =
        view |> element("#dedup-batch-confirm button[phx-click=confirm_batch]") |> render_click()

      assert html =~ "2 cópias movidas para a quarentena. 2 grupos resolvidos."
      assert Enum.all?(losers, &(Tracks.get(&1.id).status == :quarantined))
      assert Tracks.get(rated.id).status == :present
      # The emptied filter gives way to what is left to decide.
      assert has_element?(view, "#copy-#{rated.id}")
      refute has_element?(view, "#dedup-batch")

      view |> element("button[phx-click=undo]") |> render_click()
      assert Enum.all?(losers, &(Tracks.get(&1.id).status == :present))
      assert length(Dedup.list_pending()) == 3
    end

    test "the batch event without its confirmation moves nothing", %{conn: conn} do
      insert(:track, content_sha256: "h", bitrate_kbps: 320)
      dup = insert(:track, content_sha256: "h", bitrate_kbps: 128)
      {:ok, _} = Dedup.detect()
      {:ok, view, _html} = live(conn, ~p"/dedup")

      render_click(view, "resolve_batch", %{})
      assert has_element?(view, "#dedup-batch-confirm")
      assert Tracks.get(dup.id).status == :present
    end
  end

  test "each group is a keyboard stop and the page names its keys", %{conn: conn} do
    insert(:track, content_sha256: "h", bitrate_kbps: 320)
    insert(:track, content_sha256: "h", bitrate_kbps: 128)
    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    {:ok, view, _html} = live(conn, ~p"/dedup")

    assert has_element?(view, "#duplicate-decisions[phx-hook]")
    assert has_element?(view, "#dedup-group-#{group.id}[tabindex='0'][data-dedup-group]")
    assert has_element?(view, "#dedup-group-#{group.id} button[data-dedup-primary]")
    assert has_element?(view, "#dedup-group-#{group.id} button[data-dedup-keep-all]")
    assert has_element?(view, "#dedup-keys kbd", "Enter")
  end

  @tag :tmp_dir
  test "a delayed group action cannot change a comparison hidden by the search", %{
    conn: conn,
    tmp_dir: root
  } do
    %{group: group, keep: keep, dup: dup} = exact_pair(root)
    {:ok, view, _} = live(conn, "/dedup?q=other")
    assert has_element?(view, "#dedup-no-results")

    render_click(view, "pick_keeper", %{"group" => group.id, "track" => dup.id})
    render_click(view, "resolve", %{"group" => group.id, "track" => keep.id})
    render_click(view, "ignore", %{"group" => group.id})

    assert Dedup.get_group(group.id).status == :pending
    view |> element("#dedup-clear") |> render_click()
    assert has_element?(view, "#keeper-#{keep.id}[checked]")
    refute has_element?(view, "#dedup-confirm-#{group.id}")
  end

  @tag :tmp_dir
  test "a type that disappeared while reading a track no longer hides other groups", %{
    conn: conn,
    tmp_dir: root
  } do
    %{keep: keep} = exact_pair(root)
    {:ok, view, _} = live(conn, "/dedup?q=Sina&tipo=near_meta")
    assert has_element?(view, "#copy-#{keep.id}")
    assert has_element?(view, "button[phx-value-type=all][aria-pressed=true]")
  end

  @tag :tmp_dir
  test "returning from a copy restores the review scope without a pending confirmation",
       %{conn: conn, tmp_dir: root} do
    %{group: group, keep: keep} = exact_pair(root)
    {:ok, view, _} = live(conn, ~p"/dedup")
    view |> form("#dedup-search", q: "Sina") |> render_change()
    assert_patch(view, "/dedup?q=Sina")
    view |> element("button[phx-value-type=exact_hash]") |> render_click()
    scope = "/dedup?q=Sina&tipo=exact_hash"
    assert_patch(view, scope)
    view |> element("#dedup-group-#{group.id} [data-dedup-primary]") |> render_click()
    assert has_element?(view, "#dedup-confirm-#{group.id}")

    path = "/track/#{keep.id}?from=dedup&q=Sina&tipo=exact_hash"

    {:ok, detail, _} =
      view
      |> element("#copy-#{keep.id} a[href='#{path}']")
      |> render_click()
      |> follow_redirect(conn, path)

    {:ok, back, _} =
      detail |> element("#track-return") |> render_click() |> follow_redirect(conn, scope)

    assert has_element?(back, "#dedup-search input[value=Sina]")
    assert has_element?(back, "button[phx-value-type=exact_hash][aria-pressed=true]")
    refute has_element?(back, "#dedup-confirm-#{group.id}")
    assert has_element?(back, "#copy-#{keep.id}")
  end

  @tag :tmp_dir
  test "search combines tags and credits and never moves a hidden group", %{
    conn: conn,
    tmp_dir: root
  } do
    %{dup: dup} = exact_pair(root)
    {:ok, _} = Tracks.update(dup, %{tags: ["com defeito"]})
    insert(:track, content_sha256: "other", tag_title: "Noite")
    insert(:track, content_sha256: "other", tag_title: "Noite")
    {:ok, _} = Dedup.detect()
    {:ok, view, _} = live(conn, ~p"/dedup")
    view |> form("#dedup-search", q: "DJAVAN defeito") |> render_change()
    assert has_element?(view, "tr", "com defeito")
    assert has_element?(view, "[data-dedup-warning]", "com defeito")
    refute has_element?(view, "#dedup-batch")
    refute has_element?(view, "article h2", "Noite")
    render_click(view, "resolve_batch", %{})
    refute has_element?(view, "#dedup-batch-confirm")
    view |> form("#dedup-search", q: "zzz") |> render_change()
    assert has_element?(view, "#dedup-no-results")
    view |> element("#dedup-clear") |> render_click()
    assert has_element?(view, "article h2", "Noite")
  end

  @tag :tmp_dir
  test "only hand-picked imports move after reviewing the exact keepers, with one file undo", %{
    conn: conn,
    tmp_dir: root
  } do
    for n <- 1..3 do
      for {prefix, artist, title, kbps} <- [
            {"a", "João Vale", "Luar #{n}", 320},
            {"b", "Canal", "Luar #{n} - João Vale (vídeo)", 128}
          ] do
        path = "_Inbox/#{prefix}#{n}.mp3"
        File.write!(Path.join(root, path), path)

        insert(:track,
          rel_path: path,
          filename: Path.basename(path),
          tag_artist: artist,
          tag_title: title,
          norm_title: Normalize.normalize(title),
          norm_artist: Normalize.normalize(artist),
          source_playlist: if(prefix == "b", do: "youtube"),
          gold_manual: if(prefix == "b", do: false),
          gold_status: if(prefix == "b", do: :confirmed),
          duration_ms: 180_000,
          bitrate_kbps: kbps
        )
      end
    end

    assert {:ok, %{import_meta: 3}} = Dedup.detect()
    {:ok, view, _} = live(conn, ~p"/dedup")
    refute has_element?(view, "#dedup-batch")
    view |> form("#dedup-search", q: "joao youtube") |> render_change()
    assert has_element?(view, "article", "Nomes diferentes")
    [one, two, _] = Enum.sort_by(Dedup.list_pending(), & &1.keeper_track.rel_path)
    for g <- [one, two], do: view |> element("#dedup-select-#{g.id}") |> render_click()
    view |> element("#dedup-batch button[phx-click=review_selected]") |> render_click()
    assert has_element?(view, "#dedup-batch-confirm", "b2.mp3")
    assert has_element?(view, "#dedup-batch-confirm", "Ouro desativado")
    assert has_element?(view, "tr", "desativado por você")
    refute has_element?(view, "#dedup-batch-confirm", "b3.mp3")
    assert File.exists?(Path.join(root, "_Inbox/b1.mp3"))
    other = Enum.find(one.members, &(!&1.is_keeper))
    view |> element("#copy-#{other.track_id} input") |> render_click()
    refute has_element?(view, "#dedup-batch-confirm")
    view |> element("#dedup-batch button[phx-click=review_selected]") |> render_click()
    view |> element("#dedup-batch-confirm button[phx-click=apply_selected]") |> render_click()
    for path <- ~w(a1 b2), do: refute(File.exists?(Path.join(root, "_Inbox/#{path}.mp3")))
    for path <- ~w(b1 a2 a3 b3), do: assert(File.exists?(Path.join(root, "_Inbox/#{path}.mp3")))
    view |> element("[data-dedup-undo]") |> render_click()
    assert length(Dedup.list_pending()) == 3
    for path <- ~w(a1 b2), do: assert(File.exists?(Path.join(root, "_Inbox/#{path}.mp3")))
  end

  @tag :tmp_dir
  test "new DJ tags invalidate an open batch", %{conn: conn, tmp_dir: root} do
    %{dup: dup, group: group} = exact_pair(root)
    {:ok, view, _} = live(conn, ~p"/dedup")
    view |> element("#dedup-select-#{group.id}") |> render_click()
    view |> element("[phx-click=review_selected]") |> render_click()
    {:ok, _} = Tracks.update(dup, %{tags: ["rara"]})
    view |> element("[phx-click=apply_selected]") |> render_click()
    assert has_element?(view, "[data-dedup-warning]", "rara")
    assert Tracks.get(dup.id).status == :present
  end

  test "the duration gap stays visible through individual confirmation", %{conn: conn} do
    for {ms, rate} <- [{180_000, 320}, {183_033, 140}] do
      insert(:track,
        norm_artist: "banda",
        norm_title: "luar",
        duration_ms: ms,
        bitrate_kbps: rate
      )
    end

    {:ok, _} = Dedup.detect()
    [group] = Dedup.list_pending()
    {:ok, view, _} = live(conn, ~p"/dedup")
    refute has_element?(view, "#dedup-select-#{group.id}")
    assert has_element?(view, "[data-duration-warning]", "3,033 s")
    assert has_element?(view, "td", "3:03,0")
    render_click(view, "select", %{"group" => group.id})
    refute has_element?(view, "#dedup-batch")
    view |> element("button[phx-click=resolve]") |> render_click()
    assert has_element?(view, "[data-duration-warning]", "início e o fim")
    assert has_element?(view, "#dedup-confirm-#{group.id}")
  end

  @tag :tmp_dir
  test "the copies' waves share one time scale", %{conn: conn, tmp_dir: root} do
    %{group: group, keep: keep, dup: dup} = exact_pair(root)
    keep |> Ecto.Changeset.change(duration_ms: 200_000) |> Beatgrid.Repo.update!()
    dup |> Ecto.Changeset.change(duration_ms: 100_000) |> Beatgrid.Repo.update!()

    {:ok, view, _html} = live(conn, ~p"/dedup")
    # The half-length copy draws half of the lane; the rest stays blank.
    assert has_element?(view, "#copy-wave-#{group.id}-#{keep.id}[data-to='1.0']")
    assert has_element?(view, "#copy-wave-#{group.id}-#{dup.id}[data-to='2.0']")
  end
end

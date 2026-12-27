defmodule BeatgridWeb.ReviewLiveTest do
  use BeatgridWeb.ConnCase, async: false, oban: true

  import Mox
  import Phoenix.LiveViewTest
  import Beatgrid.Factory

  alias Beatgrid.Library.NameSync
  alias Beatgrid.Organization

  setup do
    insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
    :ok
  end

  defp pending_rename do
    track =
      insert(:track,
        filename: "old.mp3",
        rel_path: "MPB/old.mp3",
        tag_title: "Sina",
        tag_artist: "Djavan",
        soundcharts_song:
          build(:soundcharts_song,
            credit_name: "Djavan",
            name: "Sina",
            image_url: "https://img.test/cover.jpg"
          ),
        sc_match_confidence: :high
      )

    {:ok, _} = NameSync.propose()
    NameSync.list_by(status: :pending) |> Enum.find(&(&1.track_id == track.id))
  end

  defp pending_low_rename do
    track =
      insert(:track,
        filename: "z.mp3",
        rel_path: "MPB/z.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "Bola", name: "Sete"),
        sc_match_confidence: :low
      )

    {:ok, _} = NameSync.propose()
    NameSync.list_by(status: :pending) |> Enum.find(&(&1.track_id == track.id))
  end

  defp select_btn(id), do: "button[phx-click=toggle_select][phx-value-id='#{id}']"

  describe "toast tone" do
    test "an outcome is framed by what happened, not by the happy path" do
      alias BeatgridWeb.ReviewLive

      assert ReviewLive.toast_tone({:applied, %{applied: 3, failed: 0}}) == :ok
      assert ReviewLive.toast_tone({:undone, %{undone: 3}}) == :ok

      # A partial apply moved part of the disk and left part behind: the DJ has
      # to notice, so it may not wear the success frame.
      assert ReviewLive.toast_tone({:applied, %{applied: 2, failed: 1}}) == :warn
      assert ReviewLive.toast_tone({:budget_exhausted, %{}}) == :warn

      assert ReviewLive.toast_tone({:error, :re_resolve}) == :error

      # Nothing went wrong and nothing was achieved.
      assert ReviewLive.toast_tone({:no_match, %{}}) == :neutral
    end
  end

  test "shows the three tabs and a pending rename card", %{conn: conn} do
    suggestion = pending_rename()

    {:ok, view, html} = live(conn, ~p"/revisao")

    assert has_element?(view, "h1", "Revisão de sugestões")
    assert html =~ "Renomeações"
    assert html =~ "Classificação"
    assert html =~ "Auditoria"
    assert has_element?(view, "##{suggestion.id} dl dt", "Atual")
    assert has_element?(view, "##{suggestion.id} dl dt", "Proposta")
    assert has_element?(view, "##{suggestion.id} dl dd", "Djavan - Sina.mp3")
    assert has_element?(view, "##{suggestion.id} button[phx-click=reject]", "Rejeitar")

    assert has_element?(
             view,
             "a[href='/track/#{suggestion.track_id}?aba=renames&from=review']",
             "Sina"
           )

    # global player present; no local review-player
    assert html =~ ~s(id="player-audio")
    refute html =~ ~s(id="review-player")
    # album art on the card
    assert html =~ "https://img.test/cover.jpg"
  end

  test "a blocked rename shows how to edit it on the same recording", %{conn: conn} do
    proposal = pending_rename()
    error = "O nome não cabe nesta pasta. Edite a sugestão com um nome mais curto."
    {:ok, _} = NameSync.refine(proposal, %{error: error})
    {:ok, view, _} = live(conn, ~p"/revisao")
    assert has_element?(view, "##{proposal.id} p", error)
    view |> element("##{proposal.id} button[phx-click=edit_start]") |> render_click()
    assert has_element?(view, "##{proposal.id} input[name=value]")
  end

  test "uses the shell's scroll and keeps review content under the main landmark", %{conn: conn} do
    {:ok, view, html} = live(conn, ~p"/revisao")

    assert has_element?(view, "main#workspace-content h1", "Revisão de sugestões")
    refute html =~ "h-[calc(100vh_-_5rem)]"
    refute html =~ "flex h-screen"
  end

  test "marking a card lifts the apply count without touching its DB status", %{conn: conn} do
    r = pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    refute render(view) =~ "Aplicar 1 no disco"

    html = view |> element(select_btn(r.id)) |> render_click()
    assert html =~ "Aplicar 1 no disco"
    assert has_element?(view, "#review-selection", "1 marcada")
    # the key fix: selecting is ephemeral — it must NOT mutate the row (no reorder/reload)
    assert NameSync.get(r.id).status == :pending

    view |> element(select_btn(r.id)) |> render_click()
    refute render(view) =~ "Aplicar 1 no disco"
  end

  test "inspect a mixed batch and remove a rename from the classification queue", %{conn: conn} do
    rename = pending_rename()
    t = insert(:track, tag_title: "Outra faixa", rel_path: "_Inbox/Outra faixa.mp3")

    {:ok, move} =
      Organization.create_suggestion(%{
        track_id: t.id,
        from_rel_path: t.rel_path,
        to_genre_folder: "mpb",
        source: :claude
      })

    {:ok, view, _html} = live(conn, ~p"/revisao?aba=renames")
    refute has_element?(view, "#review-batch-preview")
    view |> element(select_btn(rename.id)) |> render_click()
    render_patch(view, ~p"/revisao?aba=classifications")
    view |> element(select_btn(move.id)) |> render_click()

    assert has_element?(view, "#review-batch-preview summary", "Conferir lote")
    assert has_element?(view, "#batch-item-#{rename.id}", rename.to_filename)
    assert has_element?(view, "#batch-item-#{rename.id}", "MPB/old.mp3")
    assert has_element?(view, "#batch-item-#{move.id}", t.rel_path)
    assert has_element?(view, "#batch-item-#{move.id}", "MPB")
    view |> element("#batch-item-#{rename.id} button") |> render_click()
    refute has_element?(view, "#batch-item-#{rename.id}")
    assert has_element?(view, "#batch-item-#{move.id}")
    assert has_element?(view, "button[phx-click=apply]", "Aplicar 1 no disco")
    assert NameSync.get(rename.id).status == :pending
  end

  test "Selecionar todas marks every card in the tab", %{conn: conn} do
    pending_rename()
    pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    html = view |> element("button[phx-click=select_all]") |> render_click()
    assert html =~ "Aplicar 2 no disco"
  end

  test "Selecionar alta confiança marks only high-confidence cards", %{conn: conn} do
    pending_rename()
    pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    html = view |> element("button[phx-click=select_high]") |> render_click()
    assert html =~ "Aplicar 1 no disco"
  end

  test "Marcar média confiança adds the mediums, composing with alta", %{conn: conn} do
    pending_rename()
    pending_low_rename()

    insert(:track,
      filename: "m.mp3",
      rel_path: "MPB/m.mp3",
      soundcharts_song: build(:soundcharts_song, credit_name: "Trio", name: "Xote"),
      sc_match_confidence: :medium
    )

    {:ok, _} = NameSync.propose()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    # mediums only — the low card stays out
    html = view |> element("button[phx-click=select_medium]") |> render_click()
    assert html =~ "Aplicar 1 no disco"

    # composing with alta selects medium-and-up
    html = view |> element("button[phx-click=select_high]") |> render_click()
    assert html =~ "Aplicar 2 no disco"
  end

  test "a group checkbox says how much of it is marked and lets go of a full group", %{
    conn: conn
  } do
    high = pending_rename()
    low = pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    assert has_element?(view, "button[phx-click=select_high][aria-checked=false]")
    assert has_element?(view, "button[phx-click=select_all][aria-checked=false]")

    view |> element(select_btn(high.id)) |> render_click()
    assert has_element?(view, "button[phx-click=select_high][aria-checked=true]")
    assert has_element?(view, "button[phx-click=select_all][aria-checked=mixed]")
    assert has_element?(view, "#{select_btn(high.id)}[aria-checked=true]")

    view |> element("button[phx-click=select_high]") |> render_click()
    assert has_element?(view, "#{select_btn(high.id)}[aria-checked=false]")

    # The lows are decided one by one: the group has no checkbox, only the queue has.
    view |> element("button[phx-click=select_all]") |> render_click()
    assert has_element?(view, "#{select_btn(low.id)}[aria-checked=true]")
    assert has_element?(view, "h2", "confira uma a uma")

    view |> element("button[phx-click=select_all]") |> render_click()
    refute has_element?(view, "button[phx-click=apply]")
  end

  test "marking all leaves a rejected suggestion out", %{conn: conn} do
    rejected = pending_rename()
    {:ok, _} = NameSync.set_status(rejected, :rejected)
    open = pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    view |> element("button[phx-click=select_all]") |> render_click()
    view |> element("button[phx-click=apply]") |> render_click()

    assert [job] = all_enqueued(worker: Beatgrid.Workers.ReviewApplyWorker)
    assert job.args["ids"] == [open.id]
  end

  test "the queue reads from the surest group down, a rename with no match included", %{
    conn: conn
  } do
    high = pending_rename()
    low = pending_low_rename()
    {:ok, _} = NameSync.refine(low, %{confidence: nil, rationale: "sem catálogo"})
    {:ok, _} = NameSync.refine(high, %{rationale: "mesma gravação"})
    {:ok, view, html} = live(conn, ~p"/revisao")

    assert [first, second] =
             html
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("article")
             |> LazyHTML.attribute("id")

    assert {first, second} == {high.id, low.id}
    assert has_element?(view, "h2", "SEM MATCH")
    assert html =~ "sem catálogo"
    refute html =~ "mesma gravação"
  end

  test "while a name is being edited, saving it is the only strong action", %{conn: conn} do
    first = pending_rename()
    second = pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")
    view |> element(select_btn(first.id)) |> render_click()
    assert has_element?(view, "button[phx-click=apply].bg-primary-deep")

    view |> element("##{second.id} button[phx-click=edit_start]") |> render_click()
    assert has_element?(view, "#edit-#{second.id} button.bg-primary-deep", "Salvar")
    assert has_element?(view, "button[phx-click=apply]:not(.bg-primary-deep)", "Aplicar 1")
  end

  test "an audit flag nobody translated still shows as it was written", %{conn: conn} do
    r = pending_rename()

    for {flag, sentence} <- [
          {"do_not_rename/medley", "Melhor não renomear, o nome junta duas músicas"},
          {"verify/other", "Vale conferir"},
          {"odd_flag/odd_cause", "odd_flag, odd_cause"}
        ] do
      {:ok, _} = NameSync.set_reason(NameSync.get(r.id), "[audit:#{flag}] soundcharts: A - B")
      {:ok, view, _html} = live(conn, ~p"/revisao?aba=auditoria")
      assert has_element?(view, "##{r.id} p", sentence)
      {:ok, view, _html} = live(conn, ~p"/revisao?aba=renames")
      assert has_element?(view, "##{r.id} p", "Auditoria:")
    end
  end

  test "Limpar clears the current selection", %{conn: conn} do
    pending_rename()
    pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    view |> element("button[phx-click=select_all]") |> render_click()
    html = view |> element("button[phx-click=clear_selection]") |> render_click()
    refute html =~ "Aplicar 2 no disco"
  end

  test "canceling an inline edit returns focus to that suggestion's edit button", %{conn: conn} do
    first = pending_rename()
    second = pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")
    edit_button = "button[phx-click=edit_start]"

    refute has_element?(view, "#{edit_button}[phx-mounted]")

    for suggestion <- [first, second] do
      view |> element("##{suggestion.id} #{edit_button}") |> render_click()
      view |> element("#edit-#{suggestion.id} button[phx-click=edit_cancel]") |> render_click()

      assert has_element?(view, "##{suggestion.id} #{edit_button}[phx-mounted]")

      refute has_element?(
               view,
               "article:not([id='#{suggestion.id}']) #{edit_button}[phx-mounted]"
             )
    end

    view |> element("nav a[href='/revisao?aba=auditoria']") |> render_click()
    view |> element("nav a[href='/revisao?aba=renames']") |> render_click()
    refute has_element?(view, "#{edit_button}[phx-mounted]")
  end

  test "editing a rename updates the proposed filename and marks the card", %{conn: conn} do
    r = pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    view |> element("button[phx-click=edit_start][phx-value-id='#{r.id}']") |> render_click()

    view
    |> form("#edit-#{r.id}", %{value: "Custom - Name.mp3", sid: r.id, type: "rename"})
    |> render_submit()

    assert has_element?(view, "##{r.id} button[phx-click=edit_start][phx-mounted]")
    assert NameSync.get(r.id).to_filename == "Custom - Name.mp3"
    assert render(view) =~ "Aplicar 1 no disco"
  end

  test "an invalid edit keeps the editor open and leaves the proposal out of the disk batch", %{
    conn: conn
  } do
    rename = pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")
    view |> element("##{rename.id} button[phx-click=edit_start]") |> render_click()

    view
    |> form("#edit-#{rename.id}", %{value: "   "})
    |> render_submit()

    assert has_element?(view, "#edit-#{rename.id}")
    assert has_element?(view, "#flash-error", "Não foi possível salvar a proposta")
    refute has_element?(view, "button[phx-click=apply]")
    assert NameSync.get(rename.id).status == :pending
    assert NameSync.get(rename.id).to_filename == rename.to_filename
  end

  test "saving a proposal that left the queue leaves other suggestions untouched", %{conn: conn} do
    stale = pending_rename()
    other = pending_low_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")
    view |> element("##{stale.id} button[phx-click=edit_start]") |> render_click()
    {:ok, _} = NameSync.set_status(stale, :applied)
    send(view.pid, {:reevaluate_progress, %{status: :done}})
    refute has_element?(view, "#edit-#{stale.id}")

    render_submit(view, "edit_save", %{
      "sid" => stale.id,
      "type" => "rename",
      "value" => "Novo.mp3"
    })

    assert has_element?(view, "#flash-error", "A proposta saiu da fila")
    refute has_element?(view, "button[phx-click=apply]")
    assert NameSync.get(stale.id).to_filename == stale.to_filename
    assert NameSync.get(other.id).status == :pending
  end

  test "entry opens a queue with work while an explicit tab keeps past decisions visible", %{
    conn: conn
  } do
    rename = pending_rename()
    {:ok, _} = NameSync.set_status(rename, :rejected)

    track = insert(:track)

    {:ok, _} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: "mpb",
        source: :claude,
        confidence: 0.9
      })

    {:ok, view, _} = live(conn, ~p"/revisao")
    assert has_element?(view, "a[aria-current=page]", "Classificação")
    assert has_element?(view, "nav a[href='/revisao?aba=renames'] span", "0")
    view |> element("nav a[href='/revisao?aba=renames']") |> render_click()
    assert_patch(view, ~p"/revisao?aba=renames")
    assert has_element?(view, "a[aria-current=page]", "Renomeações")
    assert has_element?(view, "h2", "Rejeitadas")
    assert has_element?(view, "##{rename.id} button[phx-click=reject]")
    refute has_element?(view, select_btn(rename.id))
  end

  test "an empty tab leads to its next pending queue and keeps existing selections", %{conn: conn} do
    track = insert(:track)

    {:ok, suggestion} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: "mpb",
        source: :claude
      })

    {:ok, view, _} = live(conn, ~p"/revisao?aba=classifications")
    view |> element(select_btn(suggestion.id)) |> render_click()

    for {tab, heading} <- [
          {"renames", "Nenhuma renomeação pendente"},
          {"auditoria", "Nenhum alerta de auditoria"}
        ] do
      render_patch(view, ~p"/revisao?aba=#{tab}")
      assert has_element?(view, "#review-empty h2", heading)

      view |> element("#review-empty a", "Revisar 1 classificação") |> render_click()
      assert_patch(view, ~p"/revisao?aba=classifications")
      assert has_element?(view, "#review-selection", "1 marcada")
    end
  end

  test "an empty classification queue leads back to the library when no other queue has work", %{
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/revisao?aba=classifications")
    assert has_element?(view, "#review-empty h2", "Nenhuma classificação pendente")
    assert has_element?(view, "#review-empty a[href='/']", "Voltar à biblioteca")
  end

  test "a queue with only rejected classifications stays reachable from the menu", %{conn: conn} do
    track = insert(:track)

    {:ok, move} =
      Organization.create_suggestion(%{
        track_id: track.id,
        from_rel_path: track.rel_path,
        to_genre_folder: "mpb",
        source: :claude
      })

    {:ok, _} = Beatgrid.Review.reject(move)
    {:ok, view, _} = live(conn, ~p"/revisao")
    assert has_element?(view, "a[aria-current=page]", "Classificação")
    assert has_element?(view, "##{move.id} button[phx-click=reject]")
  end

  test "a flagged decision still opens the audit queue when no suggestion awaits approval", %{
    conn: conn
  } do
    rename = pending_rename()
    {:ok, flagged} = NameSync.set_reason(rename, "[audit:verify/title] conferir gravação")
    {:ok, _} = NameSync.set_status(flagged, :rejected)

    {:ok, view, _} = live(conn, ~p"/revisao")
    assert has_element?(view, "a[aria-current=page]", "Auditoria")
    assert has_element?(view, "button[phx-click=dismiss_audit]")

    assert has_element?(view, "a[href='/track/#{flagged.track_id}?aba=auditoria&from=review']")
    refute has_element?(view, "h2", "Rejeitadas")
  end

  test "track details return to the review queue without retaining an armed selection", %{
    conn: conn
  } do
    rename = pending_rename()
    {:ok, view, _} = live(conn, ~p"/revisao?aba=renames")
    view |> element(select_btn(rename.id)) |> render_click()
    assert has_element?(view, "#review-selection", "1 marcada")

    path = "/track/#{rename.track_id}?aba=renames&from=review"

    {:ok, detail, _} =
      view |> element("a[href='#{path}']") |> render_click() |> follow_redirect(conn, path)

    {:ok, returned, _} =
      detail
      |> element("#track-return")
      |> render_click()
      |> follow_redirect(conn, ~p"/revisao?aba=renames")

    assert has_element?(returned, "a[href='/revisao?aba=renames'][aria-current=page]")
    assert has_element?(returned, "##{rename.id}")
    refute render(returned) =~ "Aplicar 1 no disco"
  end

  test "review queues follow the URL and preserve selections when revisiting them", %{conn: conn} do
    rename = pending_rename()

    t =
      insert(:track, rel_path: "_Inbox/x.mp3", filename: "x.mp3", tag_title: "X", tag_artist: "Y")

    {:ok, _} =
      Organization.create_suggestion(%{
        track_id: t.id,
        from_rel_path: "_Inbox/x.mp3",
        to_genre_folder: "mpb",
        source: :claude,
        confidence: 0.92,
        reason: "soa como MPB"
      })

    {:ok, view, _html} = live(conn, ~p"/revisao")

    assert has_element?(
             view,
             "nav[aria-label='Tipos de revisão'] a[href='/revisao?aba=renames'][aria-current=page]"
           )

    view |> element(select_btn(rename.id)) |> render_click()

    html =
      view
      |> element("a[href='/revisao?aba=classifications'][data-phx-link-state=push]")
      |> render_click()

    assert_patch(view, ~p"/revisao?aba=classifications")
    assert has_element?(view, "a[href='/revisao?aba=classifications'][aria-current=page]")
    assert has_element?(view, "a[href='/generos']", "Editar critérios de gênero")
    # A sure suggestion keeps the AI's reason one click away.
    refute html =~ "soa como MPB"
    reason = view |> element("button[phx-click=toggle_explanations]") |> render_click()
    assert reason =~ "IA:"
    assert reason =~ "soa como MPB"

    assert has_element?(view, "a[href='/track/#{t.id}?aba=classifications&from=review']")
    assert html =~ "Aplicar 1 no disco"
    assert has_element?(view, "#review-selection", "1 marcada em outra fila")

    assert render_patch(view, ~p"/revisao") =~ "Djavan - Sina.mp3"
    assert render(view) =~ "Aplicar 1 no disco"
    assert render_patch(view, ~p"/revisao?aba=classifications") =~ "soa como MPB"
  end

  test "card play controls target the global player", %{conn: conn} do
    pending_rename()
    {:ok, _view, html} = live(conn, ~p"/revisao")
    assert html =~ "beatgrid:play"
    assert html =~ "#player-audio"
    refute html =~ ~s(id="review-player")
  end

  test "the auditoria tab lists flagged renames and dismisses a flag", %{conn: conn} do
    r = pending_rename()
    {:ok, _} = NameSync.set_reason(r, "[audit:verify/title] soundcharts: Djavan - Sina")

    {:ok, view, _html} = live(conn, ~p"/revisao")

    html = view |> element("a[href='/revisao?aba=auditoria']") |> render_click()
    assert html =~ "Vale conferir, o título não bate"

    view |> element("button[phx-click=dismiss_audit][phx-value-id='#{r.id}']") |> render_click()

    refute NameSync.get(r.id).reason =~ "[audit:"
    refute render(view) =~ "Vale conferir"
  end

  test "an audit action on a card that already left the queue flashes instead of crashing", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/revisao?aba=auditoria")

    for event <- ~w(dismiss_audit quarantine) do
      render_click(view, event, %{"id" => Ecto.UUID.generate()})
      assert has_element?(view, "#flash-error", "A sugestão saiu da fila")
    end
  end

  test "apply enqueues a durable job and the broadcast delivers the undo toast", %{conn: conn} do
    r = pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    view |> element(select_btn(r.id)) |> render_click()
    view |> element("button[phx-click=apply]") |> render_click()

    assert [job] = all_enqueued(worker: Beatgrid.Workers.ReviewApplyWorker)
    assert job.args["ids"] == [r.id]
    assert render(view) =~ "Aplicando"

    Beatgrid.Operations.broadcast_undone(%{batch_id: Ecto.UUID.generate(), undone: 2, failed: 0})
    assert has_element?(view, "button[phx-click=apply][disabled]", "Aplicando")

    send(view.pid, {:review_applied, %{batch_id: "b1", applied: 1, failed: 0}})
    assert render(view) =~ "Desfazer"
  end

  test "the undo outlives the toast: applied batches are listed on load", %{conn: conn} do
    track = insert(:track)
    batch = Uniq.UUID.uuid7()

    {:ok, _} =
      Beatgrid.Operations.record(%{
        track_id: track.id,
        kind: :rename,
        from: "Old.mp3",
        to: "New.mp3",
        batch_id: batch
      })

    # A fresh mount — no toast in sight, which is exactly the state that used to
    # strand a DJ who had reloaded the page after applying.
    {:ok, view, html} = live(conn, ~p"/revisao")

    assert html =~ "Lotes aplicados"
    assert html =~ "1 mudança de nome"
    assert html =~ "Você aplicou"

    assert has_element?(
             view,
             "button[phx-click=undo][phx-value-batch=\"#{batch}\"]",
             "Desfazer 1 alteração"
           )
  end

  test "a partial apply is not dressed as a success", %{conn: conn} do
    pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    send(view.pid, {:review_applied, %{batch_id: "b1", applied: 1, failed: 1}})
    toast = view |> element("#review-toast") |> render()

    assert toast =~ "1 aplicadas no disco, 1 falharam"
    assert toast =~ "border-amber/35"
    refute toast =~ "border-green/30"
  end

  test "two review tabs each report the result of their own undo", %{conn: conn} do
    pending_rename()
    {:ok, first, _html} = live(conn, ~p"/revisao")
    {:ok, second, _html} = live(conn, ~p"/revisao")
    first_batch = Ecto.UUID.generate()
    second_batch = Ecto.UUID.generate()

    for {view, batch_id} <- [{first, first_batch}, {second, second_batch}] do
      send(view.pid, {:review_applied, %{batch_id: batch_id, applied: 1, failed: 0}})
      view |> element("#review-toast button[phx-click=undo]") |> render_click()
      assert_enqueued(worker: Beatgrid.Workers.UndoBatchWorker, args: %{batch_id: batch_id})
    end

    Beatgrid.Operations.broadcast_undo_failed(%{batch_id: second_batch, reason: "cancelled"})
    assert has_element?(second, "#review-toast", "Não consegui desfazer o lote inteiro")
    refute has_element?(first, "#review-toast", "Não consegui desfazer o lote inteiro")

    Beatgrid.Operations.broadcast_undone(%{batch_id: first_batch, undone: 1, failed: 0})
    assert has_element?(first, "#review-toast", "1 alterações desfeitas")
    assert has_element?(second, "#review-toast", "Não consegui desfazer o lote inteiro")
  end

  test "a failed apply or undo releases the screen with an error toast", %{conn: conn} do
    rename = pending_rename()
    {:ok, view, _html} = live(conn, ~p"/revisao")

    send(view.pid, {:review_applied, %{batch_id: "b1", applied: 1, failed: 0}})
    view |> element("#review-toast button[phx-click=undo]") |> render_click()
    view |> element(select_btn(rename.id)) |> render_click()
    assert has_element?(view, "button[phx-click=apply][disabled]", "Desfazendo")

    send(view.pid, {:batch_undo_failed, %{batch_id: "b1", reason: "boom"}})
    toast = view |> element("#review-toast") |> render()
    assert toast =~ "Não consegui desfazer o lote inteiro"
    assert toast =~ "border-coral/35"
    refute has_element?(view, "button[phx-click=apply][disabled]")

    send(view.pid, {:review_apply_failed, %{reason: "boom"}})
    assert view |> element("#review-toast") |> render() =~ "A aplicação parou antes de terminar"
    refute has_element?(view, "button[phx-click=apply][disabled]")
  end

  test "folder reevaluation selector reserves the standard control height", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/revisao?aba=renames")

    assert has_element?(view, ~s(select[aria-label="Reavaliar com IA por pasta"].h-8))
  end

  test "a scope click enqueues a ReevaluateWorker", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/revisao")

    view
    |> element("button[phx-value-scope='unevaluated']")
    |> render_click()

    assert [job] = all_enqueued(worker: Beatgrid.Workers.ReevaluateWorker)
    assert job.args["scope"] == "unevaluated"
  end

  test "a progress tick renders the live progress bar", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/revisao")

    send(
      view.pid,
      {:reevaluate_progress, %{batch_id: "b1", status: :running, done: 3, total: 10}}
    )

    assert render(view) =~ "3 de 10"
  end

  test "re-avaliar com IA updates a rename suggestion's name via job + progress", %{conn: conn} do
    pending_rename()

    stub(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
      {:ok,
       %{
         "resolutions" => [
           %{
             "index" => 1,
             "same_recording" => false,
             "artist" => "Forró In The Dark",
             "title" => "Cajuína",
             "confidence" => 0.7,
             "rationale" => "versão forró"
           }
         ]
       }}
    end)

    {:ok, view, _html} = live(conn, ~p"/revisao")
    view |> element("button[phx-value-scope='pending']") |> render_click()

    [job] = all_enqueued(worker: Beatgrid.Workers.ReevaluateWorker)
    perform_job(Beatgrid.Workers.ReevaluateWorker, job.args)

    html = render(view)
    assert html =~ "Forró In The Dark - Cajuína"
  end
end

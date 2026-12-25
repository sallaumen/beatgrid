defmodule BeatgridWeb.NightCheckLiveTest do
  # async: false: the library root, the executables and the queue are app-wide.
  use BeatgridWeb.ConnCase, async: false
  use Oban.Testing, repo: Beatgrid.Repo

  import Beatgrid.NightCheckFixture
  import Mox
  import Phoenix.LiveViewTest

  alias Beatgrid.Audio.IntegrityCheckerMock
  alias Beatgrid.{Backup, GroupSessions, Library, Playback, Repo, SetGroups, Sets}
  alias Beatgrid.Playback.QuietMode
  alias Beatgrid.Workers.DbBackupWorker

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup :isolate_library_root
  setup :machine_ready
  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    stub(IntegrityCheckerMock, :check, fn path ->
      if File.regular?(path), do: :ok, else: {:error, :enoent}
    end)

    :ok
  end

  defp set_of(tracks, name \\ "Baile") do
    {:ok, set} = Sets.create_filled(name, tracks)
    set
  end

  defp run(view) do
    view |> element("#night-run") |> render_click()
    render_async(view, 5_000)
  end

  defp hear(view, answer) do
    render_hook(element(view, "#sound-test"), "sound_played", %{"device" => "Mesa USB"})
    view |> element("#sound-#{answer}") |> render_click()
  end

  defp state?(view, id, state), do: has_element?(view, "#check-#{id}[data-state=#{state}]")

  # Holds every decode until the test releases it.
  defp hold_decodes do
    test = self()

    stub(IntegrityCheckerMock, :check, fn _path ->
      send(test, {:decoding, self()})

      receive do
        :release -> :ok
        :crash -> raise "decoder blew up"
      end
    end)
  end

  test "is a menu destination under Sets e palco", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vistoria")

    assert has_element?(
             view,
             "#app-destinations [aria-label='Sets e palco'] a[href='/vistoria'][aria-current=page]",
             "Vistoria"
           )
  end

  test "without any set points to where one is made", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vistoria")
    assert has_element?(view, "#night-no-sets a[href='/set']")
    refute has_element?(view, "#night-run")
  end

  test "nothing is claimed before a run, and the sound keeps the night from being safe", %{
    conn: conn
  } do
    set = set_of([ready_track(), ready_track()])
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set.id}")
    refute has_element?(view, "#night-verdict")

    run(view)

    assert has_element?(
             view,
             "#night-verdict[data-state=playable]",
             "Falta conferir: Saída de som"
           )

    assert has_element?(view, "#night-verdict time")
    assert state?(view, :sound, "unknown")

    hear(view, "sim")
    assert has_element?(view, "#night-verdict[data-state=safe]", "A noite está segura")
    assert has_element?(view, "#check-sound", "Mesa USB")
    # Safe never hides what this screen does not look at.
    assert has_element?(view, "#night-limits", "internet")

    # A device change means the ear heard another output.
    render_hook(element(view, "#sound-test"), "sound_devices_changed", %{})
    assert has_element?(view, "#night-verdict[data-state=playable]")
  end

  test "a missing file stops the night and leads to its place in the rescue page", %{conn: conn} do
    gone = ready_track(tag_title: "Sumida")
    set = set_of([ready_track(), gone])
    File.rm!(Path.join(Library.library_root(), gone.rel_path))
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set.id}")
    run(view)

    assert has_element?(view, "#night-verdict[data-state=stop]", "Não comece ainda")
    # The gravest check comes first.
    assert has_element?(view, "#night-checks > li:first-child#check-files[data-state=blocking]")
    assert has_element?(view, "#check-files a", "Sumida")
    assert has_element?(view, "#check-files a[href='/resgate#arquivos-danificados']")
    # Fine checks shrink to a line without a list.
    refute has_element?(view, "#check-disk ul")
  end

  test "a file nobody could judge is unknown, not broken", %{conn: conn} do
    stub(IntegrityCheckerMock, :check, fn _path -> {:error, {:unchecked, :tool_missing}} end)
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set_of([ready_track()]).id}")
    run(view)
    hear(view, "sim")

    assert state?(view, :files, "unknown")
    assert has_element?(view, "#check-files", "o ffmpeg não foi encontrado")

    assert has_element?(
             view,
             "#night-verdict[data-state=playable]",
             "Falta conferir: Arquivos do set"
           )
  end

  test "not hearing both sides stops the night, and asking again clears the answer", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set_of([ready_track()]).id}")
    run(view)
    refute has_element?(view, "#sound-sim")
    hear(view, "nao")
    assert has_element?(view, "#night-verdict[data-state=stop]")

    render_hook(element(view, "#sound-test"), "sound_played", %{"device" => nil})
    assert state?(view, :sound, "unknown")
    assert has_element?(view, "#sound-sim")
  end

  test "the tone waits while a set plays in another window", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set_of([ready_track()]).id}")
    run(view)

    render_hook(element(view, "#sound-test"), "sound_probe", %{})
    assert_reply(view, %{playing: false})
    # Maintenance stays held a while after the music, and after boot; that alone is not music.
    :sys.replace_state(QuietMode, &%{&1 | hold: make_ref(), lost?: false})
    on_exit(fn -> :sys.replace_state(QuietMode, &%{&1 | hold: nil, lost?: false}) end)
    assert Playback.quiet_mode_active?()
    render_hook(element(view, "#sound-test"), "sound_probe", %{})
    assert_reply(view, %{playing: false})

    Playback.activate_quiet_mode()
    render_hook(element(view, "#sound-test"), "sound_probe", %{})
    assert_reply(view, %{playing: true})

    render_hook(element(view, "#sound-test"), "sound_refused", %{"reason" => "playing"})
    assert has_element?(view, "#check-sound", "Tem música tocando")
    assert state?(view, :sound, "unknown")
  end

  test "shows how far it got, and one crashed check becomes unknown with the reason", %{
    conn: conn
  } do
    hold_decodes()
    set = set_of([ready_track(), ready_track()])
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set.id}")
    view |> element("#night-run") |> render_click()
    refute has_element?(view, "#night-verdict")

    assert_receive {:decoding, first}
    assert_receive {:decoding, second}
    send(first, :release)
    assert eventually(fn -> has_element?(view, "#night-progress", "1 de 2 arquivos") end)
    # The live region stays quiet between steps; the counter is for the eyes.
    assert has_element?(view, "#night-announcer[role=status]")

    send(second, :crash)
    render_async(view, 5_000)
    assert state?(view, :files, "unknown")
    assert has_element?(view, "#check-files", "decoder blew up")
    assert has_element?(view, "#night-verdict")
  end

  test "a whole check that dies leaves the other verdicts standing", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set_of([ready_track()]).id}")
    # A broken configuration raises inside the checks that read it, and only there.
    Application.put_env(:beatgrid, Beatgrid.NightCheck, :broken)
    run(view)

    assert state?(view, :disk, "unknown")
    assert has_element?(view, "#check-disk", "Esta conferência falhou")
    assert state?(view, :files, "ok")
  end

  test "changing the set during a run drops the run, and after it drops the verdict", %{
    conn: conn
  } do
    hold_decodes()
    first = set_of([ready_track()], "Primeiro")
    second = set_of([ready_track()], "Segundo")
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{first.id}")
    view |> element("#night-run") |> render_click()
    assert_receive {:decoding, decoder}
    monitor = Process.monitor(decoder)

    view |> form("#night-set-form", %{set: second.id}) |> render_change()
    assert_patch(view, ~p"/vistoria?set=#{second.id}")
    assert_receive {:DOWN, ^monitor, :process, ^decoder, _}
    refute has_element?(view, "#night-verdict")
    refute has_element?(view, "#night-checks")

    # The tone of the abandoned run ends late.
    render_hook(view, "sound_played", %{"device" => nil})
    refute has_element?(view, "#night-checks")

    stub(IntegrityCheckerMock, :check, fn _path -> :ok end)
    run(view)
    assert has_element?(view, "#night-verdict")
    view |> form("#night-set-form", %{set: first.id}) |> render_change()
    refute has_element?(view, "#night-verdict")
  end

  test "an edit to the set after the run takes the verdict back", %{conn: conn} do
    set = set_of([ready_track()])
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set.id}")
    run(view)
    assert has_element?(view, "#night-verdict")

    {:ok, _} = Sets.append(set, ready_track())
    assert eventually(fn -> not has_element?(view, "#night-verdict") end)
    assert has_element?(view, "#night-notice", "O set mudou")
  end

  test "a new backup settles its check without another run", %{conn: conn} do
    path = backup(30)
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set_of([ready_track()]).id}")
    run(view)
    assert state?(view, :backup, "warning")

    view |> element("#check-backup button", "Fazer backup agora") |> render_click()
    assert_enqueued(worker: DbBackupWorker)
    assert has_element?(view, "#check-backup [role=status]", "Backup em andamento")

    File.touch!(path)
    Backup.broadcast_tick()
    assert eventually(fn -> state?(view, :backup, "ok") end)
  end

  test "opens on the set changed last, and offers the groups' queues", %{conn: conn} do
    older = set_of([ready_track()], "Antigo")
    newer = set_of([ready_track()], "Novo")
    past = ~U[2026-01-01 00:00:00Z]

    for table <- ["rec_sets", "rec_set_tracks"],
        do: Repo.update_all(table, set: [updated_at: past])

    {:ok, _} = Sets.append(older, ready_track())

    {:ok, group} = SetGroups.create("Sexta", :planner)
    SetGroups.link(group.id, newer.id, 30, :planner)
    {:ok, session} = GroupSessions.start(group.id, :booth)

    {:ok, view, _} = live(conn, ~p"/vistoria")
    assert has_element?(view, "#night-set option[selected]", "Antigo")

    view |> form("#night-set-form", %{set: session.id}) |> render_change()
    assert_patch(view, ~p"/vistoria?set=#{session.id}")

    assert has_element?(
             view,
             "#night-set optgroup option[value='#{session.id}'][selected]",
             "Sexta"
           )

    run(view)
    assert state?(view, :files, "ok")
  end

  test "an unknown set says so instead of checking another one in silence", %{conn: conn} do
    set_of([ready_track()])

    for bad <- [Ecto.UUID.generate(), "nope"] do
      {:ok, view, _} =
        conn |> live(~p"/vistoria?set=#{bad}") |> follow_redirect(conn, ~p"/vistoria")

      assert has_element?(view, "#flash-error", "Set não encontrado")
    end
  end

  test "a pending record opens at the part of its page that fixes it", %{conn: conn} do
    bare = ready_track(tag_title: "Sem tempo", bpm_detected: nil)
    set = set_of([ready_track(), bare])
    {:ok, view, _} = live(conn, ~p"/vistoria?set=#{set.id}")
    run(view)

    assert state?(view, :set, "warning")

    assert has_element?(
             view,
             "#check-set a[href='/track/#{bare.id}?set_id=#{set.id}#track-edit']"
           )

    assert has_element?(view, "#check-set a[href='/set/#{set.id}']", "Abrir o set")
  end

  defp eventually(check, tries \\ 100) do
    cond do
      check.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(check, tries - 1)
    end
  end
end

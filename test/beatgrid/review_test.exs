defmodule Beatgrid.ReviewTest do
  # async: false — apply_approved/0 touches disk and overrides :library_root.
  use Beatgrid.DataCase, async: false

  alias Beatgrid.Library.{NameSync, RenameSuggestion, Tracks}
  alias Beatgrid.Operations
  alias Beatgrid.Organization
  alias Beatgrid.Review
  alias Beatgrid.Soundcharts.Response
  alias Beatgrid.Tagging.Mock

  setup :isolate_library_root

  setup tags do
    if root = tags[:tmp_dir] do
      File.mkdir_p!(Path.join(root, "_Inbox"))
    end

    :ok
  end

  defp search_response(items),
    do: {:ok, %Response{data: items, quota_remaining: 999, status: 200}}

  defp song_attrs do
    %{
      sc_uuid: "uuid-1",
      name: "Disritmia",
      credit_name: "Casuarina",
      isrc: "BRKMM0900046",
      release_date: ~D[2010-01-05],
      label: "Agente Digital",
      genres: [],
      tempo_bpm: 141.57,
      music_key: 11,
      music_mode: 0,
      energy: 0.63,
      valence: 0.87,
      danceability: 0.72,
      raw: %{}
    }
  end

  describe "decisions" do
    test "approve, reject and edit drive the rename suggestion's status and target" do
      insert(:track,
        filename: "x.mp3",
        rel_path: "MPB/x.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "Artist", name: "Song"),
        sc_match_confidence: :medium
      )

      {:ok, _} = NameSync.propose()
      [r] = NameSync.list_by(status: :pending)

      assert {:ok, _} = Review.approve(r)
      assert NameSync.get(r.id).status == :approved

      assert {:ok, _} = Review.reject(NameSync.get(r.id))
      assert NameSync.get(r.id).status == :rejected

      assert {:ok, _} = Review.edit(NameSync.get(r.id), "Custom - Name.mp3")
      edited = NameSync.get(r.id)
      assert edited.to_filename == "Custom - Name.mp3"
      assert edited.status == :approved
    end

    test "queue_renames sinks rejected (ignored) cards to the bottom" do
      insert(:track,
        filename: "a.mp3",
        rel_path: "MPB/a.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "A", name: "One"),
        sc_match_confidence: :medium
      )

      insert(:track,
        filename: "z.mp3",
        rel_path: "MPB/z.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "B", name: "Two"),
        sc_match_confidence: :medium
      )

      {:ok, _} = NameSync.propose()

      # Reject the FIRST card (by path order) — it must fall below the pending one.
      [first, _second] = Review.queue_renames()
      {:ok, _} = Review.reject(first)

      assert [%{status: :pending}, %{status: :rejected} = last] = Review.queue_renames()
      assert last.id == first.id
    end

    test "approve_high_confidence approves only high-confidence pending items per tab" do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      t_1 = insert(:track, rel_path: "_Inbox/a.mp3", filename: "a.mp3")
      t_2 = insert(:track, rel_path: "_Inbox/b.mp3", filename: "b.mp3")

      {:ok, high} =
        Organization.create_suggestion(%{
          track_id: t_1.id,
          from_rel_path: "_Inbox/a.mp3",
          to_genre_folder: "mpb",
          source: :claude,
          confidence: 0.95
        })

      {:ok, low} =
        Organization.create_suggestion(%{
          track_id: t_2.id,
          from_rel_path: "_Inbox/b.mp3",
          to_genre_folder: "mpb",
          source: :claude,
          confidence: 0.4
        })

      Review.approve_high_confidence(:classifications)

      assert Organization.get(high.id).status == :approved
      assert Organization.get(low.id).status == :pending
    end
  end

  describe "audit actions" do
    test "dismiss_audit strips the [audit:...] flag, keeping it as a normal rename" do
      insert(:track,
        filename: "x.mp3",
        rel_path: "MPB/x.mp3",
        soundcharts_song: build(:soundcharts_song, credit_name: "A", name: "B"),
        sc_match_confidence: :medium
      )

      {:ok, _} = NameSync.propose()
      [s] = NameSync.list_by(status: :pending)
      {:ok, flagged} = NameSync.set_reason(s, "[audit:verify/title] soundcharts: A - B")

      assert {:ok, cleaned} = Review.dismiss_audit(flagged)
      assert cleaned.reason == "soundcharts: A - B"
    end

    @tag :tmp_dir
    test "quarantine_track moves the file to _Quarantine and rejects the suggestion", %{
      tmp_dir: root
    } do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/bad.mp3"), "x")

      track =
        insert(:track,
          rel_path: "MPB/bad.mp3",
          filename: "bad.mp3",
          genre_folder: "mpb",
          soundcharts_song: build(:soundcharts_song, credit_name: "A", name: "B"),
          sc_match_confidence: :low
        )

      {:ok, _} = NameSync.propose()
      [s] = NameSync.list_by(status: :pending)

      assert {:ok, _} = Review.quarantine_track(s)
      assert File.exists?(Path.join(root, "_Quarantine/bad.mp3"))
      refute File.exists?(Path.join(root, "MPB/bad.mp3"))
      assert Tracks.get(track.id).status == :quarantined
      assert NameSync.get(s.id).status == :rejected

      # A second tab still holds the same card after the first quarantine.
      assert {:error, :already_quarantined} = Review.quarantine_track(s)
      assert Operations.count(track_id: track.id, kind: :quarantine) == 1

      # The move is recorded, so Resgate can bring the file back.
      assert {:ok, restored} = Beatgrid.Rescue.restore_from_quarantine(Tracks.get(track.id))
      assert restored.rel_path == "MPB/bad.mp3"
      assert File.exists?(Path.join(root, "MPB/bad.mp3"))
    end

    test "re_resolve relinks the track, rejects the suspect rename, and re-proposes" do
      track =
        insert(:track,
          tag_title: "Disritmia",
          tag_artist: "Casuarina",
          norm_title: "disritmia",
          norm_artist: "casuarina",
          filename: "old.mp3",
          rel_path: "MPB/old.mp3",
          soundcharts_song: build(:soundcharts_song, credit_name: "Wrong", name: "Song"),
          sc_match_confidence: :low
        )

      {:ok, _} = NameSync.propose()
      [s] = NameSync.list_by(status: :pending)
      {:ok, flagged} = NameSync.set_reason(s, "[audit:wrong_song] suspect")

      expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term ->
        search_response([
          %{uuid: "uuid-1", name: "Disritmia", credit_name: "Casuarina", release_date: nil}
        ])
      end)

      expect(Beatgrid.Soundcharts.Mock, :get_song, fn "uuid-1" ->
        {:ok, %Response{data: song_attrs(), quota_remaining: 998, status: 200}}
      end)

      assert {:ok, :resolved} = Review.re_resolve(flagged)
      assert NameSync.get(flagged.id).status == :rejected
      assert Tracks.get_with_song(track.id).soundcharts_song.credit_name == "Casuarina"
      assert [fresh] = NameSync.list_by(status: :pending)
      assert fresh.to_filename == "Casuarina - Disritmia.mp3"
    end

    test "re_resolve with no match rejects the suspect rename and leaves the track unlinked" do
      track =
        insert(:track,
          tag_title: "Obscure",
          tag_artist: "Nobody",
          norm_title: "obscure",
          norm_artist: "nobody",
          filename: "old.mp3",
          rel_path: "MPB/old.mp3",
          soundcharts_song: build(:soundcharts_song, credit_name: "Wrong", name: "Song"),
          sc_match_confidence: :low
        )

      {:ok, _} = NameSync.propose()
      [s] = NameSync.list_by(status: :pending)
      {:ok, flagged} = NameSync.set_reason(s, "[audit:wrong_song] suspect")

      expect(Beatgrid.Soundcharts.Mock, :search_song, fn _term -> search_response([]) end)

      assert {:ok, :no_match} = Review.re_resolve(flagged)
      assert NameSync.get(flagged.id).status == :rejected
      assert Tracks.get(track.id).soundcharts_song_id == nil
    end
  end

  describe "apply_selected/1" do
    test "with no ids applies nothing" do
      assert {:ok, %{applied: 0, failed: 0}} = Review.apply_selected([])
    end

    @tag :tmp_dir
    test "applies only the chosen suggestions, leaving the rest pending", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/A.mp3"), "a")
      File.write!(Path.join(root, "MPB/B.mp3"), "b")

      insert(:track,
        rel_path: "MPB/A.mp3",
        filename: "A.mp3",
        genre_folder: "mpb",
        soundcharts_song: build(:soundcharts_song, credit_name: "Art", name: "One"),
        sc_match_confidence: :high
      )

      insert(:track,
        rel_path: "MPB/B.mp3",
        filename: "B.mp3",
        genre_folder: "mpb",
        soundcharts_song: build(:soundcharts_song, credit_name: "Art", name: "Two"),
        sc_match_confidence: :high
      )

      {:ok, _} = NameSync.propose()
      [chosen, other] = NameSync.list_by(status: :pending) |> Enum.sort_by(& &1.from_filename)

      assert {:ok, %{applied: 1, failed: 0}} = Review.apply_selected([chosen.id])

      assert NameSync.get(chosen.id).status == :applied
      assert NameSync.get(other.id).status == :pending
      assert File.exists?(Path.join(root, "MPB/Art - One.mp3"))
      assert File.exists?(Path.join(root, "MPB/B.mp3"))
    end

    @tag :tmp_dir
    test "never touches the disk for a suggestion the user rejected", %{tmp_dir: root} do
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/A.mp3"), "a")

      insert(:track,
        rel_path: "MPB/A.mp3",
        filename: "A.mp3",
        genre_folder: "mpb",
        soundcharts_song: build(:soundcharts_song, credit_name: "Art", name: "One"),
        sc_match_confidence: :high
      )

      {:ok, _} = NameSync.propose()
      [suggestion] = NameSync.list_by(status: :pending)
      {:ok, rejected} = Review.reject(suggestion)

      assert {:ok, %{applied: 0, failed: 0}} = Review.apply_selected([rejected.id])

      assert NameSync.get(rejected.id).status == :rejected
      assert File.exists?(Path.join(root, "MPB/A.mp3"))
      refute File.exists?(Path.join(root, "MPB/Art - One.mp3"))
    end
  end

  describe "suggestions_for_scope/1 + reevaluate_chunk/1" do
    import Mox
    setup :verify_on_exit!

    defp pending_rename(attrs) do
      n = :erlang.unique_integer([:positive])
      filename = "Cajuina-#{n}.mp3"
      rel_path = "_Inbox/#{filename}"

      track =
        insert(
          :track,
          Keyword.merge(
            [
              status: :present,
              tag_title: "Cajuina",
              filename: filename,
              rel_path: rel_path,
              soundcharts_song:
                build(:soundcharts_song, credit_name: "Caetano Veloso", name: "Cajuína")
            ],
            attrs[:track] || []
          )
        )

      {:ok, sug} =
        %RenameSuggestion{}
        |> RenameSuggestion.changeset(
          Map.merge(
            %{
              track_id: track.id,
              from_rel_path: track.rel_path,
              from_filename: track.filename,
              to_filename: "Caetano Veloso - Cajuína.mp3",
              status: :pending
            },
            attrs[:sug] || %{}
          )
        )
        |> Repo.insert()

      {track, sug}
    end

    test "unevaluated scope returns only pending suggestions without a rationale" do
      {_t_1, s_1} = pending_rename(sug: %{rationale: nil})
      {_t_2, _s_2} = pending_rename(sug: %{rationale: "already evaluated"})

      ids =
        Review.suggestions_for_scope(%{"scope" => "unevaluated"}) |> Enum.map(& &1.id)

      assert ids == [s_1.id]
    end

    test "folder scope filters by the track's genre_folder" do
      {_t_1, s_1} = pending_rename(track: [genre_folder: "forro_roots"])
      {_t_2, _s_2} = pending_rename(track: [genre_folder: "mpb"])

      ids =
        Review.suggestions_for_scope(%{"scope" => "folder", "folder" => "forro_roots"})
        |> Enum.map(& &1.id)

      assert ids == [s_1.id]
    end

    test "one scope resolves a single open suggestion; an unknown or malformed id resolves none" do
      {_t_1, s_1} = pending_rename(sug: %{status: :rejected})
      {_t_2, _s_2} = pending_rename([])
      {_t_3, applied} = pending_rename(sug: %{status: :applied})

      scope = &Review.suggestions_for_scope(%{"scope" => "one", "id" => &1})

      assert [%{id: id, track: %{soundcharts_song: %{name: "Cajuína"}}}] = scope.(s_1.id)
      assert id == s_1.id
      assert scope.(applied.id) == []
      assert scope.(Ecto.UUID.generate()) == []
      assert scope.("not-a-uuid") == []
    end

    test "reevaluate_tracks sends only the given tracks' pending suggestions to the verifier" do
      {t_1, s_1} = pending_rename([])
      {_t_2, s_2} = pending_rename([])
      {t_3, _rejected} = pending_rename(sug: %{status: :rejected})

      expect(Beatgrid.AI.Mock, :complete, fn prompt, _s, _o ->
        assert prompt =~ t_1.filename
        refute prompt =~ t_3.filename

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

      assert {:ok, %{updated: 1}} = Review.reevaluate_tracks([t_1.id, t_3.id])
      assert Repo.get(RenameSuggestion, s_1.id).rationale =~ "forró"
      assert Repo.get(RenameSuggestion, s_2.id).rationale == nil
      assert {:ok, %{updated: 0}} = Review.reevaluate_track(Ecto.UUID.generate())
    end

    @tag :tmp_dir
    test "an abbreviated replacement stays editable if its target is taken before applying",
         %{tmp_dir: root} do
      {track, suggestion} = pending_rename([])
      artist = String.duplicate("Á", 145)
      title = String.duplicate("Z", 140)

      expect(Beatgrid.AI.Mock, :complete, fn _, _, _ ->
        {:ok,
         %{
           "resolutions" => [
             %{
               "index" => 1,
               "same_recording" => false,
               "artist" => artist,
               "title" => title,
               "confidence" => 0.7,
               "rationale" => "outra gravação"
             }
           ]
         }}
      end)

      assert 1 = Review.reevaluate_chunk([%{suggestion | track: Tracks.get_with_song(track.id)}])
      saved = NameSync.get(suggestion.id)
      assert byte_size(saved.to_filename) <= 255
      assert saved.rationale =~ "outra gravação"
      assert saved.rationale =~ artist <> " - " <> title
      source = Path.join(root, track.rel_path)
      taken = Path.join([root, "_Inbox", saved.to_filename])
      File.write!(source, "our recording")
      File.write!(taken, "another recording")
      assert {:ok, %{failed: 1}} = Review.apply_selected([saved.id])
      pending = NameSync.get(saved.id)
      assert pending.status == :pending
      assert pending.error =~ "nome mais curto"
      assert File.read!(source) == "our recording"
      assert {:error, _invalid} = Review.edit(pending, String.duplicate("ç", 256))
      assert {:ok, _} = Review.edit(pending, "Escolha do DJ.mp3")
      assert {:ok, %{applied: 1}} = Review.apply_selected([pending.id])
      assert File.read!(Path.join([root, "_Inbox", "Escolha do DJ.mp3"])) == "our recording"
      assert File.read!(taken) == "another recording"
      assert NameSync.get(saved.id).error == nil
    end

    test "a name the DJ typed while the AI was reading stays" do
      {track, suggestion} = pending_rename([])
      sent = %{suggestion | track: Tracks.get_with_song(track.id)}

      expect(Beatgrid.AI.Mock, :complete, fn _, _, _ ->
        {:ok, _} = Review.edit(NameSync.get(suggestion.id), "Escolha do DJ.mp3")

        {:ok,
         %{
           "resolutions" => [
             %{
               "index" => 1,
               "same_recording" => false,
               "artist" => "IA",
               "title" => "Outra",
               "confidence" => 0.9,
               "rationale" => "outra gravação"
             }
           ]
         }}
      end)

      assert 0 = Review.reevaluate_chunk([sent])
      saved = NameSync.get(suggestion.id)
      assert {saved.to_filename, saved.status} == {"Escolha do DJ.mp3", :approved}
    end

    test "reevaluate_chunk re-evaluates a rejected suggestion and resets it to pending" do
      {track, sug} =
        pending_rename(track: [genre_folder: "forro_roots"], sug: %{status: :rejected})

      expect(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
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

      assert 1 =
               Review.reevaluate_chunk([
                 %{sug | track: Tracks.get_with_song(track.id)}
               ])

      reloaded = Repo.get(RenameSuggestion, sug.id)
      assert reloaded.status == :pending
      assert reloaded.to_filename == "Forró In The Dark - Cajuína.mp3"
      assert reloaded.rationale =~ "forró"
    end
  end

  describe "reevaluate via scope one" do
    import Mox
    setup :verify_on_exit!

    test "updates the suggestion + art flag from the AI verdict, no Soundcharts call" do
      insert(:genre_folder,
        key: "forro_roots",
        display_name: "Forró Roots",
        dir_name: "Forró Roots",
        description: "raiz"
      )

      track =
        insert(:track,
          status: :present,
          genre_folder: "forro_roots",
          tag_title: "Cajuina",
          filename: "Cajuina.mp3",
          rel_path: "_Inbox/Cajuina.mp3",
          soundcharts_song:
            build(:soundcharts_song, credit_name: "Caetano Veloso", name: "Cajuína"),
          sc_match_confidence: :low
        )

      {:ok, sug} =
        %RenameSuggestion{}
        |> RenameSuggestion.changeset(%{
          track_id: track.id,
          from_rel_path: track.rel_path,
          from_filename: track.filename,
          to_filename: "Caetano Veloso - Cajuína.mp3",
          confidence: :low,
          status: :pending
        })
        |> Repo.insert()

      expect(Beatgrid.AI.Mock, :complete, fn _p, _s, _o ->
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

      suggestions = Review.suggestions_for_scope(%{"scope" => "one", "id" => sug.id})
      assert 1 = Review.reevaluate_chunk(suggestions)

      reloaded = Repo.get(RenameSuggestion, sug.id)
      assert reloaded.to_filename == "Forró In The Dark - Cajuína.mp3"
      assert reloaded.rationale =~ "forró"
      assert reloaded.status == :pending
      assert Tracks.get(track.id).sc_art_trusted == false
    end
  end

  describe "apply_approved/0 + Operations.undo_batch/1" do
    @tag :tmp_dir
    test "applies approved rename + classification to disk, tags the genre, all reversible",
         %{tmp_dir: root} do
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      stub(Mock, :write_genre, fn _path, _genre -> :ok end)

      # --- approved rename ---
      File.mkdir_p!(Path.join(root, "MPB"))
      File.write!(Path.join(root, "MPB/Old.mp3"), "a")

      rtrack =
        insert(:track,
          rel_path: "MPB/Old.mp3",
          filename: "Old.mp3",
          genre_folder: "mpb",
          soundcharts_song: build(:soundcharts_song, credit_name: "Artist", name: "New"),
          sc_match_confidence: :high
        )

      {:ok, _} = NameSync.propose()
      [rename] = NameSync.list_by(status: :pending)
      {:ok, _} = Review.approve(rename)

      # --- approved classification ---
      File.write!(Path.join(root, "_Inbox/song.mp3"), "audio")

      mtrack =
        insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3", genre_folder: nil)

      {:ok, move} =
        Organization.create_suggestion(%{
          track_id: mtrack.id,
          from_rel_path: "_Inbox/song.mp3",
          to_genre_folder: "mpb",
          source: :claude,
          confidence: 0.9
        })

      {:ok, _} = Review.approve(move)

      assert {:ok, %{batch_id: batch, applied: 2, failed: 0}} = Review.apply_approved()

      # rename applied on disk
      assert File.exists?(Path.join(root, "MPB/Artist - New.mp3"))
      assert Tracks.get(rtrack.id).filename == "Artist - New.mp3"

      # classification applied on disk + genre tag mirrored
      assert File.exists?(Path.join(root, "MPB/song.mp3"))
      moved = Tracks.get(mtrack.id)
      assert moved.genre_folder == "mpb"
      assert moved.tag_genre == "MPB"

      # three operations logged (rename, move, tag)
      assert Operations.count(batch_id: batch, status: :applied) == 3

      # --- undo the whole batch ---
      assert {:ok, %{undone: 3, failed: 0}} = Operations.undo_batch(batch)

      assert File.exists?(Path.join(root, "MPB/Old.mp3"))
      assert Tracks.get(rtrack.id).filename == "Old.mp3"
      assert File.exists?(Path.join(root, "_Inbox/song.mp3"))

      reverted = Tracks.get(mtrack.id)
      assert reverted.rel_path == "_Inbox/song.mp3"
      assert reverted.tag_genre == nil

      assert Operations.count(batch_id: batch, status: :undone) == 3
    end

    defp applied_classification(root) do
      stub(Mock, :write_genre, fn _path, _genre -> :ok end)
      insert(:genre_folder, key: "mpb", display_name: "MPB", dir_name: "MPB")
      File.write!(Path.join(root, "_Inbox/song.mp3"), "audio")
      track = insert(:track, rel_path: "_Inbox/song.mp3", filename: "song.mp3", genre_folder: nil)

      {:ok, move} =
        Organization.create_suggestion(%{
          track_id: track.id,
          from_rel_path: "_Inbox/song.mp3",
          to_genre_folder: "mpb",
          source: :claude,
          confidence: 0.9
        })

      {:ok, _} = Review.approve(move)
      {track, move}
    end

    @tag :tmp_dir
    test "an undo that fails can be tried again once the file is back", %{tmp_dir: root} do
      {track, _} = applied_classification(root)
      assert {:ok, %{batch_id: batch, applied: 1}} = Review.apply_approved()
      [song, away] = [Path.join(root, "MPB/song.mp3"), Path.join(root, "fora.mp3")]

      File.rename!(song, away)
      assert {:ok, %{failed: failed}} = Operations.undo_batch(batch)
      assert failed > 0
      assert Tracks.get(track.id).rel_path == "MPB/song.mp3"

      File.rename!(away, song)
      assert {:ok, %{failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "_Inbox/song.mp3"
      assert Operations.count(batch_id: batch, status: :applied) == 0
    end

    @tag :tmp_dir
    test "a proposal whose file is away waits with its reason and applies later", %{tmp_dir: root} do
      {track, move} = applied_classification(root)
      File.write!(Path.join(root, "_Inbox/old.mp3"), "audio")
      other = insert(:track, rel_path: "_Inbox/old.mp3", filename: "old.mp3")

      rename =
        Repo.insert!(%RenameSuggestion{
          track_id: other.id,
          from_rel_path: other.rel_path,
          from_filename: "old.mp3",
          to_filename: "new.mp3"
        })

      {:ok, _} = Review.edit(rename, "Nome que o DJ digitou.mp3")
      ids = [rename.id, move.id]
      paths = for name <- ["old.mp3", "song.mp3"], do: Path.join(root, "_Inbox/#{name}")
      for path <- paths, do: File.rename!(path, path <> ".away")

      assert {:ok, %{applied: 0, failed: 2}} = Review.apply_selected(ids)

      assert [%{status: :pending, error: rename_error, to_filename: name}] =
               Review.queue_renames()

      assert [%{status: :pending, error: move_error}] = Review.queue_classifications()
      assert name == "Nome que o DJ digitou.mp3"
      for error <- [rename_error, move_error], do: assert(error =~ "O arquivo não está na pasta")

      for path <- paths, do: File.rename!(path <> ".away", path)
      assert {:ok, %{applied: 2, failed: 0}} = Review.apply_selected(ids)
      assert Tracks.get(other.id).filename == name
      assert Tracks.get(track.id).rel_path == "MPB/song.mp3"
      assert [nil, nil] = [NameSync.get(rename.id).error, Organization.get(move.id).error]
    end

    @tag :tmp_dir
    test "a typed name the disk cannot hold goes back to the card", %{tmp_dir: root} do
      File.write!(Path.join(root, "_Inbox/old.mp3"), "audio")
      track = insert(:track, rel_path: "_Inbox/old.mp3", filename: "old.mp3")

      rename =
        Repo.insert!(%RenameSuggestion{
          track_id: track.id,
          from_rel_path: track.rel_path,
          from_filename: "old.mp3",
          to_filename: "new.mp3"
        })

      {:ok, _} = Review.edit(rename, "Trio/Xote.mp3")
      assert {:ok, %{failed: 1}} = Review.apply_selected([rename.id])
      assert [%{status: :pending, error: error}] = Review.queue_renames()
      assert error =~ "barra"
    end

    @tag :tmp_dir
    test "undoing an old classification keeps a later move and a later name", %{tmp_dir: root} do
      insert(:genre_folder, key: "forro_novo", display_name: "Forró Novo", dir_name: "Forró Novo")
      {track, _} = applied_classification(root)
      # Renamed between the suggestion and the click on Aplicar.
      {:ok, _} = Beatgrid.Library.rename(Tracks.get(track.id), "Trio - Xote.mp3")
      assert {:ok, %{batch_id: batch, applied: 1}} = Review.apply_approved()

      {:ok, _, later} = Beatgrid.Library.move_to_folder(Tracks.get(track.id), "forro_novo")
      assert {:ok, %{undone: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "Forró Novo/Trio - Xote.mp3"

      assert {:ok, %{failed: 0}} = Operations.undo_batch(later)
      assert {:ok, %{failed: 0}} = Operations.undo_batch(batch)
      assert Tracks.get(track.id).rel_path == "_Inbox/Trio - Xote.mp3"
    end
  end
end

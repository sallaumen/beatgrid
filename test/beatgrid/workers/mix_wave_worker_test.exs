defmodule Beatgrid.Workers.MixWaveWorkerTest do
  use Beatgrid.DataCase, async: true, oban: true

  alias Beatgrid.Audio.WaveformMock
  alias Beatgrid.Mixes
  alias Beatgrid.Mixes.MixQuery
  alias Beatgrid.Workers.MixWaveWorker

  # The port is mocked. A regular file gives the worker a stable cache identity.
  defp recording, do: insert(:mix, audio_path: __ENV__.file)

  test "a legacy row queues one quiet-mode job, even after another hour" do
    mix = recording()
    refute Mixes.wave?(mix.id)
    refute Mixes.wave_version(mix.id)
    assert :ok = Mixes.request_wave(mix)
    assert [job] = all_enqueued(worker: MixWaveWorker)
    assert job.queue == "mixes"
    assert job.max_attempts == 2
    assert job.args == %{"mix_id" => mix.id}
    refute MixQuery.audio_in_use?(mix.id)

    job |> change(inserted_at: DateTime.add(job.inserted_at, -2, :hour)) |> Repo.update!()
    assert :ok = Mixes.request_wave(mix)
    assert [same] = all_enqueued(worker: MixWaveWorker)
    assert same.id == job.id
  end

  test "stores the trace once, without loading it with the list or touching analysis" do
    %{id: id, audio_path: path} = mix = recording()
    :ok = Mixes.subscribe()
    expect(WaveformMock, :trace, fn ^path, 250 -> {:ok, <<0, 7, 255>>} end)

    assert :ok = perform_job(MixWaveWorker, %{mix_id: id})
    assert_receive {:mix_progress, %{mix_id: ^id, stage: "wave_ready"}}
    assert Mixes.wave?(id)
    assert Mixes.wave(id) == <<0, 7, 255>>
    assert is_binary(Mixes.wave_version(id))
    assert [%{id: ^id, status: :ready, wave: nil}] = Mixes.list_mixes()

    assert :ok = Mixes.request_wave(mix)
    refute_enqueued(worker: MixWaveWorker)
    assert :ok = perform_job(MixWaveWorker, %{mix_id: id})
  end

  test "deletion and a missing cache both cancel before decoding" do
    mix = insert(:mix, audio_path: nil)
    assert :ok = Mixes.request_wave(mix)
    refute_enqueued(worker: MixWaveWorker)
    assert {:cancel, :no_audio} = perform_job(MixWaveWorker, %{mix_id: mix.id})
    assert {:cancel, :mix_not_found} = perform_job(MixWaveWorker, %{mix_id: Ecto.UUID.generate()})

    missing = insert(:mix, audio_path: __ENV__.file <> ".missing")
    assert {:cancel, :no_audio} = perform_job(MixWaveWorker, %{mix_id: missing.id})
  end

  test "a download supersedes an executing read even if it reuses the same cache path" do
    mix = recording()
    assert {:ok, job} = MixWaveWorker.enqueue(mix)
    job |> change(state: "executing") |> Repo.update!()
    assert :ok = Mixes.request_wave(mix)
    refute_enqueued(worker: MixWaveWorker)
    assert :ok = Mixes.request_wave(mix, :download)
    assert :ok = Mixes.request_wave(mix, :download)
    assert [pending] = all_enqueued(worker: MixWaveWorker)
    refute pending.id == job.id
  end

  test "a new cache path cannot receive the old file's levels" do
    %{id: id} = mix = recording()
    :ok = Mixes.subscribe()

    expect(WaveformMock, :trace, fn _, 250 ->
      {:ok, _} = Mixes.update_mix(mix, %{audio_path: __ENV__.file <> ".new"})
      {:ok, <<20>>}
    end)

    assert {:cancel, :audio_changed} = perform_job(MixWaveWorker, %{mix_id: id})
    refute Mixes.wave(id)
    refute_receive {:mix_progress, %{mix_id: ^id}}
  end

  @tag :tmp_dir
  test "a replacement under the same name and size invalidates an in-flight read", %{tmp_dir: dir} do
    path = Path.join(dir, "cache.bin")
    File.write!(path, "abc")
    mix = insert(:mix, audio_path: path)

    expect(WaveformMock, :trace, fn ^path, 250 ->
      File.write!(path <> ".new", "def")
      File.rename!(path <> ".new", path)
      {:ok, <<20>>}
    end)

    assert {:cancel, :audio_changed} = perform_job(MixWaveWorker, %{mix_id: mix.id})
    refute Mixes.wave?(mix.id)
  end

  test "new downloads invalidate both stored and browser versions, even at the same path" do
    mix = recording()
    assert :ok = Mixes.save_wave(mix.id, mix.audio_path, <<1>>)
    version = Mixes.wave_version(mix.id)
    assert {:ok, _} = Mixes.update_mix(mix, %{audio_path: mix.audio_path})
    refute Mixes.wave?(mix.id)
    assert :ok = Mixes.save_wave(mix.id, mix.audio_path, <<2>>)
    refute version == Mixes.wave_version(mix.id)
  end

  test "a failed read retries once and only then notifies without failing the mix" do
    %{id: id} = recording()
    :ok = Mixes.subscribe()
    expect(WaveformMock, :trace, 2, fn _, _ -> {:error, :timeout} end)

    assert {:error, :timeout} = perform_job(MixWaveWorker, %{mix_id: id}, attempt: 1)
    refute_receive {:mix_progress, %{mix_id: ^id, stage: "wave_failed"}}
    assert {:error, :timeout} = perform_job(MixWaveWorker, %{mix_id: id}, attempt: 2)
    assert_receive {:mix_progress, %{mix_id: ^id, stage: "wave_failed"}}
    assert Mixes.get_mix(id).status == :ready
    refute Mixes.wave?(id)
  end
end

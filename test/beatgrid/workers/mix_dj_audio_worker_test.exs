defmodule Beatgrid.Workers.MixDjAudioWorkerTest do
  use Beatgrid.DataCase, async: false, oban: true
  import Beatgrid.Factory
  import Mox
  setup :verify_on_exit!
  setup :set_mox_global

  alias Beatgrid.Mixes
  alias Beatgrid.Workers.MixDjAudioWorker

  test "turns audio candidates into :audio dj parts" do
    mix = insert(:mix, duration_ms: 600_000, audio_path: "/tmp/_Mixes/a.mp3")
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
    insert(:mix_segment, mix: mix, position: 1, start_ms: 300_000)

    expect(Beatgrid.Audio.SetSegmenterMock, :dj_candidates, fn "/tmp/_Mixes/a.mp3" ->
      {:ok, [%{start_ms: 300_000, strength: 0.9}]}
    end)

    assert :ok = perform_job(MixDjAudioWorker, %{mix_id: mix.id})
    parts = Mixes.get_with_dj_parts(mix.id).dj_parts
    assert Enum.map(parts, & &1.start_ms) == [0, 300_000]
    assert Enum.all?(parts, &(&1.source == :audio))
  end

  test "no audio candidates end the detection, keep the prior division and tell the page" do
    mix = insert(:mix, duration_ms: 600_000, audio_path: "/tmp/_Mixes/empty.mp3")
    previous = insert(:dj_part, mix: mix, source: :image, dj_name: "Keep")
    expect(Beatgrid.Audio.SetSegmenterMock, :dj_candidates, fn _path -> {:ok, []} end)
    Mixes.subscribe()

    assert {:cancel, %Beatgrid.Error{code: :no_dj_found}} =
             perform_job(MixDjAudioWorker, %{mix_id: mix.id})

    assert_receive {:mix_progress, %{stage: "dj_none"}}
    assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
    assert retained.id == previous.id
  end

  test "invalid audio boundaries are errors without a completion broadcast or replacement" do
    mix = insert(:mix, duration_ms: 600_000, audio_path: "/tmp/_Mixes/invalid.mp3")
    insert(:mix_segment, mix: mix, position: 0, start_ms: 0)
    previous = insert(:dj_part, mix: mix, source: :image)
    Mixes.subscribe()

    expect(Beatgrid.Audio.SetSegmenterMock, :dj_candidates, fn _path ->
      {:ok, [%{start_ms: nil, strength: 0.9}]}
    end)

    assert {:error, %Beatgrid.Error{code: :invalid_dj_parts}} =
             perform_job(MixDjAudioWorker, %{mix_id: mix.id})

    assert [retained] = Mixes.get_with_dj_parts(mix.id).dj_parts
    assert retained.id == previous.id
    refute_received {:mix_progress, %{stage: "dj_audio", mix_id: _}}
  end

  test "a manual division cancels before the audio pass runs" do
    mix = insert(:mix, duration_ms: 600_000, audio_path: "/tmp/_Mixes/manual.mp3")
    manual = insert(:dj_part, mix: mix, source: :manual, dj_name: "Na Mão")

    # No dj_candidates expectation: Mox fails the test if the segmenter is called.
    assert {:cancel, :manual_present} = perform_job(MixDjAudioWorker, %{mix_id: mix.id})
    assert [%{id: id}] = Mixes.get_with_dj_parts(mix.id).dj_parts
    assert id == manual.id
  end
end

defmodule Beatgrid.Sets.Decision do
  @moduledoc "How an incoming passage survives edits to its pair, recording and place in the set."

  @transition_types ~w(cut fade crossfade echo filter bass_swap brake lowpass scratch_cut spinback chirp transform scribble)

  @doc "The transition-type vocabulary, in UI order — screens mirror the engine."
  @spec transition_types() :: [String.t()]
  def transition_types, do: @transition_types

  # What a seat keeps when another recording takes it: the DJ's choices, not measurements.
  @seat_choices ~w(enabled type breather trio)

  @spec replace_recording(map() | nil) :: map() | nil
  def replace_recording(saved), do: saved && Map.take(saved, @seat_choices)

  @spec keep_decision?(map()) :: boolean()
  # Existing rows distinguish hand-picked effects from suggestions by their absent reason.
  def keep_decision?(%{"enabled" => false}), do: true
  def keep_decision?(%{"learned_from_ms" => ms}) when is_integer(ms), do: true
  def keep_decision?(%{"enabled" => true} = saved), do: is_nil(saved["reason"])
  def keep_decision?(_), do: false

  @spec connect(map() | nil, map()) :: map()
  def connect(original, attrs) do
    saved = Map.take(original || %{}, ["breather", "trio"])
    Map.merge(saved, normalize_transition(attrs))
  end

  @spec change_type(map(), String.t()) :: map()
  def change_type(saved, type) do
    saved
    |> Map.take(["breather", "trio"])
    |> Map.put("type", type)
    |> normalize_transition()
  end

  @spec set_breather(map() | nil, boolean() | nil) :: map()
  def set_breather(original, state) do
    decision = original || %{"enabled" => true, "type" => "echo", "reason" => nil}
    # A pause edit keeps the pair's authored effect and learned timing.
    if is_nil(state),
      do: Map.delete(decision, "breather"),
      else: Map.put(decision, "breather", state)
  end

  @spec update_trio(map() | nil, map() | nil, Ecto.UUID.t()) :: map() | nil
  def update_trio(decision, nil, _track_id), do: decision

  def update_trio(decision, trios, track_id) do
    case trios[track_id] do
      nil -> decision && Map.delete(decision, "trio")
      intent -> Map.put(decision || %{}, "trio", intent)
    end
  end

  @doc "Keep a legacy fire point bound to the original pair when a queue snapshot outlives its order."
  @spec bind_legacy_learning(map() | nil, Ecto.UUID.t() | nil) :: map() | nil
  def bind_legacy_learning(%{"learned_from_ms" => _} = decision, from_id),
    do: Map.put_new(decision, "learned_from_track_id", from_id)

  def bind_legacy_learning(decision, _from_id), do: decision

  # Only the DECISION persists (enabled/type/reason); timing keys are dropped —
  # they froze marker positions from plan day and went stale (the "Tramontina"
  # root cause). Legacy rows may still carry them; hints always overwrite.
  # "learned_from_ms" (a REAL fire the DJ performed) is the one exception, and
  # even it is wiped here: re-deciding a pair restarts from markers.
  defp normalize_transition(attrs) do
    type = attrs["type"] || attrs[:type]
    reason = attrs["reason"] || attrs[:reason]

    decision = %{
      "enabled" => Map.get(attrs, "enabled", Map.get(attrs, :enabled, true)) != false,
      # An unknown type degrades to the SAFEST behavior (plain cut), never to an
      # overlap the engine would then execute with bogus parameters.
      "type" => if(type in @transition_types, do: type, else: "cut"),
      # Preserved when the console suggested it; nil for a hand-set transition.
      "reason" => reason
    }

    decision =
      if decision["type"] == "cut" do
        Map.merge(
          decision,
          Map.take(attrs, [
            "vocal_from_track_id",
            "finish_from_track_id",
            "repeated_entry_from_track_id"
          ])
        )
      else
        decision
      end

    decision = Map.merge(decision, Map.take(attrs, ["trio"]))

    # O override de respiro é DECISÃO (true fixa, false desliga, ausente segue
    # a cadência posicional), então sobrevive à normalização.
    case Map.get(attrs, "breather", Map.get(attrs, :breather)) do
      value when is_boolean(value) -> Map.put(decision, "breather", value)
      _cadence -> decision
    end
  end
end

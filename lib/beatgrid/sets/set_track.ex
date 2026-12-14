defmodule Beatgrid.Sets.SetTrack do
  @moduledoc "Ordered membership of a track in a `RecSet` (join row carrying `position`)."
  use Ecto.Schema

  import Ecto.Changeset

  alias Beatgrid.Library.Track
  alias Beatgrid.Sets.RecSet

  @type t :: %__MODULE__{}

  @primary_key {:id, Uniq.UUID, autogenerate: true, version: 7, type: :uuid}
  @foreign_key_type Uniq.UUID
  @timestamps_opts [type: :utc_datetime]

  schema "rec_set_tracks" do
    field :position, :integer
    field :role, :string
    # Incoming transition from the previous track — the DECISION only:
    # %{"enabled","type","reason"}, plus optional "learned_from_ms" (where the
    # DJ actually fired this pair — Sets.learn_fire_point). Fire timing is
    # otherwise derived from current markers at hint time (Sets.entry_after).
    # "vocal_from_track_id" binds a suggested phrase substitution to its pair;
    # legacy rows may still carry stale from_ms/to_ms keys, which every reader
    # ignores.
    field :transition, :map

    belongs_to :rec_set, RecSet
    belongs_to :track, Track

    timestamps()
  end

  @doc "Keep a legacy fire point bound to the original pair when a queue snapshot outlives its order."
  @spec bind_legacy_learning(map() | nil, Ecto.UUID.t() | nil) :: map() | nil
  def bind_legacy_learning(%{"learned_from_ms" => _} = decision, from_id),
    do: Map.put_new(decision, "learned_from_track_id", from_id)

  def bind_legacy_learning(decision, _from_id), do: decision

  @spec changeset(t() | Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def changeset(set_track, attrs) do
    set_track
    |> cast(attrs, [:rec_set_id, :track_id, :position, :role, :transition])
    |> validate_required([:rec_set_id, :track_id, :position])
    |> unique_constraint([:rec_set_id, :track_id])
    |> assoc_constraint(:rec_set)
    |> assoc_constraint(:track)
  end
end

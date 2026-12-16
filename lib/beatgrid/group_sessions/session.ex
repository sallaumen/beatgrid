defmodule Beatgrid.GroupSessions.Session do
  @moduledoc "A performance owns its order, not its audio. Each slot has its own identity."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Uniq.UUID, autogenerate: true, version: 7, type: :uuid}
  schema "group_sessions" do
    field :group_id, Uniq.UUID
    field :name, :string
    field :slots, {:array, :map}
    field :fx_profile, :string
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(session, attrs) do
    session
    |> cast(attrs, [:group_id, :name, :slots, :fx_profile])
    |> validate_required([:name])
    |> validate_inclusion(:fx_profile, ~w(classic roots voice pulse space psy))
  end

  # A deck can outlive the row (undo, reconnect). Carry the recording ID as
  # well as the occurrence ID, including when the same file plays twice in a row.
  def key(slot), do: slot["track_id"] <> "--" <> slot["id"]

  def recording_id(<<id::binary-size(36), "--", _::binary-size(36)>>), do: id
  def recording_id(id), do: id

  def tag(track, key) do
    if track.id == key, do: track, else: %{track | playback_id: key}
  end
end

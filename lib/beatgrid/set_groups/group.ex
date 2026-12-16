defmodule Beatgrid.SetGroups.Group do
  @moduledoc "Ordered references. The last known name makes a deleted source identifiable."
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Uniq.UUID, autogenerate: true, version: 7, type: :uuid}
  schema "set_groups" do
    field :name, :string
    field :blocks, {:array, :map}, default: []
    field :styles, :map, default: %{}
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(group, attrs) do
    group
    |> cast(attrs, [:name, :blocks, :styles])
    |> validate_required([:name])
    |> validate_length(:name, max: 120)
  end
end

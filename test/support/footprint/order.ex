# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Footprint.Order do
  @moduledoc """
  A test resource with write footprints: placing an order creates its lines (derived from
  `manage_relationship`), shipping it writes an audit row through another action (declared),
  and `ship_quietly` does the same without declaring it.
  """
  use Ash.Resource,
    domain: AshAgent.Test.Footprint.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshAgent.Effects]

  alias AshAgent.Test.Footprint.Audit

  effects do
    action :place, kind: :edit, destructive?: false, open_world?: false

    action :ship,
      kind: :edit,
      destructive?: false,
      open_world?: false,
      edits: [{Audit, [:create]}]

    action :ship_quietly, kind: :edit, destructive?: false, open_world?: false
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]

    create :place do
      accept [:name]
      argument :lines, {:array, :map}
      change manage_relationship(:lines, type: :create)
    end

    update :ship do
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.after_action(changeset, fn _changeset, order ->
          Ash.create!(Audit, %{note: "shipped"}, action: :create)
          {:ok, order}
        end)
      end
    end

    update :ship_quietly do
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.after_action(changeset, fn _changeset, order ->
          Ash.create!(Audit, %{note: "shipped"}, action: :create)
          {:ok, order}
        end)
      end
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :name, :string, public?: true
  end

  relationships do
    has_many :lines, AshAgent.Test.Footprint.Line, public?: true
  end
end

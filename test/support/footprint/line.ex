# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Footprint.Line do
  @moduledoc "A test resource: one line of an order."
  use Ash.Resource, domain: AshAgent.Test.Footprint.Domain, data_layer: Ash.DataLayer.Ets

  actions do
    defaults [:read, :destroy, create: :*, update: :*]
  end

  attributes do
    uuid_primary_key :id
    attribute :sku, :string, public?: true
  end

  relationships do
    belongs_to :order, AshAgent.Test.Footprint.Order, public?: true
  end
end

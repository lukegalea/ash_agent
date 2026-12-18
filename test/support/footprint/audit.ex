# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Footprint.Audit do
  @moduledoc "A test resource standing for the host's audit log: written beside every action."
  use Ash.Resource, domain: AshAgent.Test.Footprint.Domain, data_layer: Ash.DataLayer.Ets

  actions do
    defaults [:read, create: :*]
  end

  attributes do
    uuid_primary_key :id
    attribute :note, :string, public?: true
  end
end

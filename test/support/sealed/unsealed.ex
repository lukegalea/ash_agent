# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Anything do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true
  end
end

defmodule AshAgent.Test.Sealed.Unsealed do
  @moduledoc """
  A resource with a calculation where an attribute was, as a sealed field is, and nothing that
  seals it.
  """

  use Ash.Resource, domain: AshAgent.Test.Sealed.Anything

  attributes do
    uuid_primary_key :id
    attribute :kept, :binary
  end

  calculations do
    calculate :lost, :string, {Ash.Resource.Calculation.Concat, keys: [:id]}
  end

  actions do
    defaults [:read]

    update :write do
      accept []
      require_atomic? false
    end
  end
end

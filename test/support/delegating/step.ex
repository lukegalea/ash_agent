# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Step do
  @moduledoc "The journal of `AshAgent.Test.Delegating.Run`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Step]

  postgres do
    table "delegating_steps"
    repo AshAgent.Test.Repo
  end

  # Strict: a read or write the package makes without the tenant raises.
  multitenancy do
    strategy :attribute
    attribute :clinic_id
  end

  attributes do
    attribute :clinic_id, :string, allow_nil?: false, public?: true
  end
end

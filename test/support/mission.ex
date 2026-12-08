# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Mission do
  @moduledoc """
  The test host's mission resource: the `AshAgent.Mission` fragment on a plain
  `Ash.Resource` over Postgres, with no tenancy or policies.
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Mission]

  postgres do
    table "agent_missions"
    repo AshAgent.Test.Repo
  end

  mission do
    execution_identity(AshAgent.Test.ExecutionIdentity)
  end
end

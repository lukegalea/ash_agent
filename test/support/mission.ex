# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Mission do
  @moduledoc """
  The test host's mission resource: the `AshAgent.Mission` fragment on a plain
  `Ash.Resource` over Postgres, with no tenancy or policies. Its
  writes take the lock of `AshAgent.Test.Audited` when a test turns it on.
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
    pins(AshAgent.Test.Pins)
    done_conditions([AshAgent.Test.MissionDoneCondition, AshAgent.Test.FormerDoneCondition])
  end

  changes do
    change AshAgent.Test.Audited, on: [:create, :update]
  end
end

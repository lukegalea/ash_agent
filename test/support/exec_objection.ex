# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Objection do
  @moduledoc "The test host's objection resource: the `AshAgent.Objection` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Objection]

  postgres do
    table "agent_objections"
    repo AshAgent.Test.Repo
  end
end

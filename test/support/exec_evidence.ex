# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Evidence do
  @moduledoc "The test host's evidence resource: the `AshAgent.Evidence` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Evidence]

  postgres do
    table "agent_evidence"
    repo AshAgent.Test.Repo
  end
end

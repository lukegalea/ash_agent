# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Workspace do
  @moduledoc "The test host's workspace resource: the `AshAgent.Workspace` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Workspace]

  postgres do
    table "agent_workspaces"
    repo AshAgent.Test.Repo
  end
end

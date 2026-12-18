# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Checkpoint do
  @moduledoc "The test host's checkpoint resource: the `AshAgent.Checkpoint` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Checkpoint]

  postgres do
    table "agent_checkpoints"
    repo AshAgent.Test.Repo
  end
end

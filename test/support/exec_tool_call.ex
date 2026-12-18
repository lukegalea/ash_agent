# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ToolCall do
  @moduledoc "The test host's tool_call resource: the `AshAgent.ToolCall` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.ToolCall]

  postgres do
    table "agent_tool_calls"
    repo AshAgent.Test.Repo
  end
end

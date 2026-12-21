# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Span do
  @moduledoc "The test host's span resource: the `AshAgent.Span` fragment on a plain `Ash.Resource`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Span]

  postgres do
    table "agent_spans"
    repo AshAgent.Test.Repo
  end
end

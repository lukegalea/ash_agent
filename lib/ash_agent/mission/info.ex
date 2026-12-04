# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Info do
  @moduledoc "Reads what a host supplied in its `mission` section."

  @doc "The host's `AshAgent.ExecutionIdentity` implementation for `resource`."
  @spec execution_identity(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def execution_identity(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:mission], :execution_identity)
end

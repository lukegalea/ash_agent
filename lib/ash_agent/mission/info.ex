# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Info do
  @moduledoc "Reads what a host supplied in its `mission` section."

  @doc "The host's `AshAgent.ExecutionIdentity` implementation for `resource`."
  @spec execution_identity(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def execution_identity(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:mission], :execution_identity)

  @doc "What the host says enforces a write scope's `paths` for `resource`; nil when nothing does."
  @spec path_enforcer(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def path_enforcer(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:mission], :path_enforcer)

  @doc "The host's `AshAgent.Mission.Pins` implementation for `resource`; nil when it names none."
  @spec pins(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def pins(resource), do: Spark.Dsl.Extension.get_opt(resource, [:mission], :pins)

  @doc "The done-conditions a mission of `resource` may name; `[]` when the host lists none."
  @spec done_conditions(Ash.Resource.t() | Spark.Dsl.t()) :: [module()]
  def done_conditions(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:mission], :done_conditions, [])
end

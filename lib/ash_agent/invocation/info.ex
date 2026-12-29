# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Info do
  @moduledoc "Reads what a host supplied in its `invocation` section."

  @doc "The host's `AshAgent.ExecutionIdentity` implementation for `resource`."
  @spec execution_identity(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def execution_identity(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :execution_identity)

  @doc "The host's `AshAgent.DigestKey` implementation for `resource`."
  @spec digest_key(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def digest_key(resource), do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :digest_key)

  @doc "The host's `AshAgent.Approval.Authority` implementation for `resource`."
  @spec authority(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def authority(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :authority)

  @doc "The host's `AshAgent.ReleaseManifest` implementation for `resource`; nil when none."
  @spec release_manifest(Ash.Resource.t() | Spark.Dsl.t()) :: module() | nil
  def release_manifest(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :release_manifest)

  @doc "The host's run resource, whose runs' tool calls take their mode; nil when none."
  @spec run(Ash.Resource.t() | Spark.Dsl.t()) :: Ash.Resource.t() | nil
  def run(resource), do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :run)

  @doc "The resources the host's machinery writes in any action, which a footprint report leaves out."
  @spec footprint_machinery(Ash.Resource.t() | Spark.Dsl.t()) :: [module()]
  def footprint_machinery(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :footprint_machinery, [])

  @doc "Whether a target is told its invocation's mode, as `context.execution_context`."
  @spec pass_execution_context?(Ash.Resource.t() | Spark.Dsl.t()) :: boolean()
  def pass_execution_context?(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :pass_execution_context?, false)

  @doc "How many claims a row gets before a transient failure is final."
  @spec max_attempts(Ash.Resource.t() | Spark.Dsl.t()) :: pos_integer()
  def max_attempts(resource),
    do: Spark.Dsl.Extension.get_opt(resource, [:invocation], :max_attempts, 3)

  @doc "Whether `resource` declares the ash_oban trigger named `name`."
  @spec trigger?(Ash.Resource.t(), atom()) :: boolean()
  def trigger?(resource, name) do
    AshOban in Spark.extensions(resource) and
      Enum.any?(AshOban.Info.oban_triggers(resource), &(&1.name == name))
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Verifiers.VerifyHost do
  @moduledoc """
  Checks that a resource including `AshAgent.Mission` names its
  `AshAgent.ExecutionIdentity` implementation in the `mission` section.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    if Verifier.get_option(dsl, [:mission], :execution_identity) do
      :ok
    else
      {:error,
       DslError.exception(
         module: Verifier.get_persisted(dsl, :module),
         path: [:mission, :execution_identity],
         message:
           "a mission resource must name its AshAgent.ExecutionIdentity implementation: " <>
             "`mission do execution_identity MyApp.Module end`"
       )}
    end
  end
end

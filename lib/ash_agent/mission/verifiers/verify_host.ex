# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Verifiers.VerifyHost do
  @moduledoc """
  Checks that a resource including `AshAgent.Mission` names its
  `AshAgent.ExecutionIdentity` implementation in the `mission` section, and that each module in
  its `done_conditions` implements `AshAgent.Mission.DoneCondition`. None of the fragment's
  attributes may be sealed: an approval binds what the person read, the criteria among it, and
  is compared with the mission as it is read.

  Spark reports what a verifier finds as a compiler warning, which is an error only with
  `--warnings-as-errors`, and only when the mission resource itself is compiled.

  A verifier runs once the project's modules are compiled, and the list adds no compile-time
  dependency on the modules in it, so a listed module may itself need the mission resource to
  compile. A module that loses the behaviour later does not recompile the resource: the name is
  looked up again when it is used (`AshAgent.Mission.NamedCondition`).
  """

  use Spark.Dsl.Verifier

  alias AshAgent.Mission.NamedCondition
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    case execution_identity(dsl) ++ done_conditions(dsl) ++ sealed(dsl) do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp execution_identity(dsl) do
    if Verifier.get_option(dsl, [:mission], :execution_identity) do
      []
    else
      [
        error(
          dsl,
          :execution_identity,
          "a mission resource must name its AshAgent.ExecutionIdentity implementation: " <>
            "`mission do execution_identity MyApp.Module end`"
        )
      ]
    end
  end

  defp sealed(dsl) do
    for name <- AshAgent.Sealed.unsealable(dsl, AshAgent.Mission, []) do
      DslError.exception(
        module: Verifier.get_persisted(dsl, :module),
        path: [:attributes, name],
        message:
          "a mission resource must keep #{inspect(name)} as an attribute: a mission's approval " <>
            "is compared with the mission as it is read, so none of it can be sealed"
      )
    end
  end

  defp done_conditions(dsl) do
    for module <- Verifier.get_option(dsl, [:mission], :done_conditions) || [],
        not NamedCondition.implements?(module) do
      error(
        dsl,
        :done_conditions,
        "#{inspect(module)} does not implement AshAgent.Mission.DoneCondition, so no mission " <>
          "can name it: add `use AshAgent.Mission.DoneCondition` to it, or take it off the list"
      )
    end
  end

  defp error(dsl, option, message) do
    DslError.exception(
      module: Verifier.get_persisted(dsl, :module),
      path: [:mission, option],
      message: message
    )
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Verifiers.VerifyHost do
  @moduledoc """
  Checks that a resource including `AshAgent.Run` supplies what the fragment needs: every
  option of the `run` section; when it names a `mission`, that its invocation resource names it
  back; that it seals none of the fragment's attributes but those the package opens
  (`AshAgent.Sealed`); and, when it uses `AshOban`, triggers named `:step` and
  `:recover` that run the actions of the same names.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @options [
    agent_version: "AshAgent.AgentVersion",
    step: "AshAgent.Step",
    invocation: "AshAgent.Invocation",
    runtime: "AshAgent.Runtime"
  ]

  @sealable [:input, :output, :variables, :blocked_reason, :park_evidence, :verdict]

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    (Enum.map(@options, &option(dsl, &1)) ++
       [
         missions(dsl, module),
         sealed(dsl),
         trigger(dsl, :step, "start and every step enqueue it for a run with work to do"),
         trigger(dsl, :recover, "it queues again a run whose worker died holding the lease")
       ])
    |> List.flatten()
    |> Enum.map(fn {path, message} ->
      DslError.exception(module: module, path: path, message: message)
    end)
    |> case do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp sealed(dsl) do
    for name <- AshAgent.Sealed.unsealable(dsl, AshAgent.Run, @sealable) do
      {[:attributes, name],
       "a run resource must keep #{inspect(name)} as an attribute: the package reads it as one. " <>
         "Seal only #{Enum.map_join(@sealable, ", ", &inspect/1)}"}
    end
  end

  defp option(dsl, {name, what}) do
    if Verifier.get_option(dsl, [:run], name) do
      []
    else
      {[:run, name],
       "a run resource must name its #{what} module: `run do #{name} MyApp.Module end`"}
    end
  end

  # A call is held to its run's mission where it is requested and claimed, which is read off the
  # run its invocation resource names. One that names none would hold no call to anything.
  defp missions(dsl, module) do
    mission = Verifier.get_option(dsl, [:run], :mission)
    invocation = Verifier.get_option(dsl, [:run], :invocation)

    if is_nil(mission) or is_nil(invocation) or AshAgent.Invocation.Info.run(invocation) == module do
      []
    else
      {[:run, :mission],
       "a run resource with missions must be named by its invocation resource, or no call is " <>
         "held to its mission's write scope: `invocation do run #{inspect(module)} end` in " <>
         inspect(invocation)}
    end
  end

  defp trigger(dsl, name, why) do
    if AshOban in Spark.extensions(dsl) do
      case Enum.find(AshOban.Info.oban_triggers(dsl), &(&1.name == name)) do
        %{action: ^name} ->
          []

        nil ->
          {[:oban, :triggers],
           "a run resource using AshOban must declare a trigger named #{inspect(name)} " <>
             "running the #{inspect(name)} action; #{why}"}

        %{action: action} ->
          {[:oban, :triggers, name],
           "the #{inspect(name)} trigger must run the #{inspect(name)} action, not #{inspect(action)}"}
      end
    else
      []
    end
  end
end

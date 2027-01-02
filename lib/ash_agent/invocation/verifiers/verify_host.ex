# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Verifiers.VerifyHost do
  @moduledoc """
  Checks that a resource including `AshAgent.Invocation` supplies what the fragment needs:
  the host options of the `invocation` section (`execution_identity`, `digest_key` and
  `authority`); that it seals none of the fragment's attributes but `args`, `result` and
  `rejection_details`; when it uses `AshOban`, triggers named `:execute` and `:reconcile` that
  run the actions of the same names; and, when it names its run resource (`run`), the
  `AshAgent.Run.Changes.Wake` change on its updates.
  """

  use Spark.Dsl.Verifier

  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @sealable [:args, :result, :rejection_details]

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    [
      option(dsl, :execution_identity, AshAgent.ExecutionIdentity),
      option(dsl, :digest_key, AshAgent.DigestKey),
      option(dsl, :authority, AshAgent.Approval.Authority),
      trigger(dsl, :execute, "request enqueues it for every ready row"),
      trigger(dsl, :reconcile, "it settles rows whose lease expired or whose outcome is unknown"),
      wake(dsl),
      sealed(dsl)
    ]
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
    for name <- AshAgent.Sealed.unsealable(dsl, AshAgent.Invocation, @sealable) do
      {[:attributes, name],
       "an invocation resource must keep #{inspect(name)} as an attribute: the package reads " <>
         "it as one. Seal only #{Enum.map_join(@sealable, ", ", &inspect/1)}"}
    end
  end

  defp option(dsl, name, behaviour) do
    if Verifier.get_option(dsl, [:invocation], name) do
      []
    else
      {[:invocation, name],
       "an invocation resource must name its #{inspect(behaviour)} implementation: " <>
         "`invocation do #{name} MyApp.Module end`"}
    end
  end

  # A resource that names its run resource carries runs' tool calls: each that finishes
  # must wake its run, or the run idles until the `:step` sweep finds it.
  defp wake(dsl) do
    run = Verifier.get_option(dsl, [:invocation], :run)

    attached? =
      dsl
      |> Ash.Resource.Info.changes()
      |> Enum.any?(fn
        %{change: {AshAgent.Run.Changes.Wake, _opts}, on: on} -> :update in List.wrap(on)
        _other -> false
      end)

    if is_nil(run) or attached? do
      []
    else
      {[:changes],
       "an invocation resource that names its run resource must wake the run when a tool " <>
         "call finishes: `changes do change {AshAgent.Run.Changes.Wake, run: " <>
         "#{inspect(run)}}, on: [:update] end`. Without it every run idles until its " <>
         "`:step` sweep."}
    end
  end

  defp trigger(dsl, name, why) do
    if AshOban in Spark.extensions(dsl) do
      case Enum.find(AshOban.Info.oban_triggers(dsl), &(&1.name == name)) do
        %{action: ^name} ->
          []

        nil ->
          {[:oban, :triggers],
           "an invocation resource using AshOban must declare a trigger named #{inspect(name)} " <>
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

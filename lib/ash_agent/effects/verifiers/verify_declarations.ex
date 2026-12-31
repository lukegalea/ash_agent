# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Effects.Verifiers.VerifyDeclarations do
  @moduledoc """
  Checks each `effects` declaration against the resource's actions. See
  `AshAgent.Effects` for the rules.
  """

  use Spark.Dsl.Verifier

  alias AshAgent.Effects.Effect
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    dsl
    |> AshAgent.Effects.Info.effects()
    |> Enum.flat_map(fn effect ->
      effect
      |> problems(Ash.Resource.Info.action(dsl, effect.name), dsl)
      |> Enum.map(&error(module, effect, &1))
    end)
    |> case do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp problems(effect, nil, _dsl),
    do: ["declares effects for #{inspect(effect.name)}, which is not an action of this resource"]

  defp problems(effect, action, dsl) do
    [
      read_only(effect, action),
      approval(effect),
      posture_floor(effect),
      asks_when_tainted(effect),
      migration(effect),
      changes_access(effect),
      reconcile_with(effect, dsl),
      edits(effect),
      preconditions(effect, action),
      needs(effect),
      fails(effect)
    ]
    |> List.flatten()
  end

  defp read_only(%Effect{read_only?: true} = effect, %{type: type}) when type != :read do
    "declares #{inspect(effect.name)} read_only?: true, but it is a #{inspect(type)} action. " <>
      "Only an Ash :read action is read-only."
  end

  defp read_only(_effect, _action), do: []

  # An unknown need is rejected by the option's schema type before any verifier
  # runs; this rule enforces the `read_only?` interaction only.
  defp needs(%Effect{needs: []}), do: []

  defp needs(%Effect{needs: declared, read_only?: true} = effect) do
    # :fs is legal here — reading a file does not modify the environment, and
    # refusing the honest declaration would leave the world unrecorded where it
    # is most useful (accepted with this narrowing, 2026-12-31).
    for need <- declared, need in [:tasks] do
      "declares #{inspect(effect.name)} read_only? and needs :#{need}"
    end
  end

  defp needs(%Effect{}), do: []

  defp fails(%Effect{fails: []}), do: []

  defp fails(%Effect{fails: declared} = effect) do
    for module <- declared,
        not (match?({:module, _}, Code.ensure_compiled(module)) and
               function_exported?(module, :exception, 1)) do
      "declares #{inspect(effect.name)} fails entry #{inspect(module)}, which does not define exception/1"
    end
  end

  defp approval(%Effect{approval: :four_eyes, approver_role: nil} = effect),
    do: "declares #{inspect(effect.name)} approval: :four_eyes without an approver_role"

  defp approval(%Effect{approval: :none} = effect) do
    for {option, value} <- [
          approver_role: effect.approver_role,
          approval_expires_in: effect.approval_expires_in
        ],
        not is_nil(value),
        do: "declares #{inspect(effect.name)} #{option} with approval: :none"
  end

  defp approval(_effect), do: []

  defp posture_floor(%Effect{posture_floor?: true, approval: :four_eyes}), do: []

  defp posture_floor(%Effect{posture_floor?: true} = effect),
    do:
      "declares #{inspect(effect.name)} posture_floor?: true, which is accepted only with approval: :four_eyes"

  defp posture_floor(_effect), do: []

  defp asks_when_tainted(%Effect{asks_when_tainted?: true, approval: :none}), do: []

  defp asks_when_tainted(%Effect{asks_when_tainted?: true} = effect),
    do:
      "declares #{inspect(effect.name)} asks_when_tainted?: true, which is accepted only with approval: :none"

  defp asks_when_tainted(_effect), do: []

  defp migration(%Effect{migration?: true, approval: :none} = effect),
    do:
      "declares #{inspect(effect.name)} migration?: true with approval: :none. " <>
        "A migration needs a person: declare approval: :confirm or :four_eyes."

  defp migration(_effect), do: []

  defp changes_access(%Effect{changes_access?: true, read_only?: true} = effect),
    do: "declares #{inspect(effect.name)} changes_access?: true with read_only?: true"

  defp changes_access(_effect), do: []

  defp reconcile_with(%Effect{reconcile_with: nil}, _dsl), do: []

  defp reconcile_with(%Effect{reconcile_with: name} = effect, dsl) do
    case Ash.Resource.Info.action(dsl, name) do
      %{type: type} when type in [:read, :action] ->
        []

      nil ->
        "declares #{inspect(effect.name)} reconcile_with: #{inspect(name)}, which is not an action of this resource"

      %{type: type} ->
        "declares #{inspect(effect.name)} reconcile_with: #{inspect(name)}, a #{inspect(type)} action. " <>
          "Reconciliation reads, so it must be a :read or generic action."
    end
  end

  defp edits(%Effect{edits: edits} = effect) do
    duplicates =
      for {resource, [_, _ | _]} <- Enum.group_by(edits, &elem(&1, 0)),
          do: "declares #{inspect(effect.name)} edits for #{inspect(resource)} more than once"

    duplicates ++ Enum.flat_map(edits, &edit(effect, &1))
  end

  defp edit(effect, {resource, types}) do
    cond do
      not resource?(resource) ->
        [
          "declares #{inspect(effect.name)} edits for #{inspect(resource)}, which is not an Ash resource"
        ]

      types == [] ->
        ["declares #{inspect(effect.name)} edits for #{inspect(resource)} with no action type"]

      true ->
        for type <- types,
            not Enum.any?(Ash.Resource.Info.actions(resource), &(&1.type == type)),
            do:
              "declares #{inspect(effect.name)} edits #{inspect(type)} on #{inspect(resource)}, " <>
                "which has no #{inspect(type)} action"
    end
  end

  defp resource?(module) do
    Code.ensure_compiled(module) == {:module, module} and Ash.Resource.Info.resource?(module)
  end

  defp preconditions(effect, action) do
    inputs = Enum.map(action.arguments, & &1.name) ++ Map.get(action, :accept, [])

    for name <- effect.preconditions, name not in inputs do
      "declares #{inspect(effect.name)} precondition #{inspect(name)}, which is not an input of the action"
    end
  end

  defp error(module, effect, message) do
    DslError.exception(
      module: module,
      path: [:effects, :action, effect.name],
      message: message,
      location: Spark.Dsl.Entity.anno(effect)
    )
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Changes.Narrow do
  @moduledoc """
  Makes the run being created a child of the run that delegates, when `delegate` is what
  creates it. Any other create is untouched.

  It runs after `start` has pinned the child's version and named its principal, and refuses
  the child when either is more than the parent has: a tool that is not in the child's own
  version under the same digest, or another principal. It then holds the grant on the
  parent's row (`hold_grant`) and writes the child's reference to its parent, its narrowing,
  its budget and its trace. All of it is in the child's own create, in the transaction of the
  invocation that runs `delegate`.

  The hold is written from the parent as it was read, under its `budget_lock`, and only while
  the parent still waits for the step that made the call. When another write came first it
  matches no row, which takes the whole transaction back, and the executor runs `delegate`
  again from the parent as it now stands (`AshAgent.Delegation.Child.contended?/2`).
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Delegation.{Child, Grant, Order, Refusal}
  alias AshAgent.ExecutionIdentity
  alias AshAgent.Invocation.Target
  alias AshAgent.Run.Info

  @impl true
  def change(changeset, _opts, _context) do
    case changeset.context[:ash_agent_delegation] do
      %Order{} = order -> Ash.Changeset.before_action(changeset, &narrow(&1, order))
      _none -> changeset
    end
  end

  defp narrow(%{valid?: false} = changeset, _order), do: changeset

  defp narrow(changeset, order) do
    resource = changeset.resource
    opts = [tenant: changeset.tenant, authorize?: false]
    id = Ash.Changeset.get_attribute(changeset, :id)

    with {:ok, version} <-
           Ash.get(
             Info.agent_version(resource),
             Ash.Changeset.get_attribute(changeset, :agent_version_id),
             opts
           ),
         :ok <- principal(changeset, order.parent),
         :ok <- variables(changeset, version),
         {:ok, tools} <- tools(version, order.tools),
         :ok <- coordinates(resource, version, order.tools),
         {:ok, grant} <- hold(id, version, order, opts) do
      parent = order.parent

      Ash.Changeset.force_change_attributes(changeset, %{
        parent_run_id: parent.id,
        root_run_id: parent.root_run_id || parent.id,
        delegated_by_id: order.invocation.id,
        delegation: %{
          "tools" => tools,
          "write_scope" => order.write_scope,
          "writes" => writes?(resource, order.tools),
          "grant" => grant
        },
        envelope: Map.take(grant, ["prompt_tokens", "output_tokens", "tool_calls"]),
        budget_limit: grant["tokens"],
        deadline_at: DateTime.add(DateTime.utc_now(), grant["seconds"], :second),
        tainted?: parent.tainted?,
        correlation_id: parent.correlation_id,
        traceparent: traceparent(changeset, order)
      })
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  # The same person, as themselves or through an automation that holds no more than both
  # allow (`AshAgent.ExecutionIdentity`). The agent named beside the principal is the child's.
  defp principal(changeset, parent) do
    {type, id, person, _agent} = ExecutionIdentity.identity(parent.executing_principal)

    changeset
    |> Ash.Changeset.get_attribute(:executing_principal)
    |> ExecutionIdentity.identity()
    |> case do
      {^type, ^id, ^person, _agent} -> :ok
      {"automation", _name, ^id, _agent} when type == "person" -> :ok
      _someone_else -> refuse("that agent would run as someone else")
    end
  end

  # `start` refused a declared variable with no value; a value for one that is not declared is
  # a mistake the model should hear about, not a column nobody reads.
  defp variables(changeset, version) do
    given = Map.keys(Ash.Changeset.get_attribute(changeset, :variables) || %{})

    case Enum.map(given, &to_string/1) -- Definition.variables(version.instructions) do
      [] ->
        :ok

      [name | _] ->
        refuse("that agent declares no variable #{inspect(name, printable_limit: 60)}")
    end
  end

  # The child's own version must hold each tool as the parent has it now. `start` checked that
  # the version has not drifted, so its digests are the current ones.
  defp tools(version, tools) do
    pinned =
      for entry <- version.toolset || [],
          into: MapSet.new(),
          do: {entry["target"], entry["target_digest"]}

    Enum.reduce_while(tools, {:ok, []}, fn tool, {:ok, acc} ->
      digest = Target.digest(tool.resolved)

      if MapSet.member?(pinned, {tool.target, digest}),
        do: {:cont, {:ok, acc ++ [%{"target" => tool.target, "target_digest" => digest}]}},
        else: {:halt, refuse("that agent does not have #{tool.name}")}
    end)
  end

  # `delegate` itself is given only to an agent that coordinates reads, and nothing else.
  defp coordinates(resource, version, tools) do
    if Enum.any?(tools, &(&1.target == Child.target(resource))) and
         not Child.coordinator?(resource, version),
       do: refuse("only an agent that just coordinates reads may delegate further"),
       else: :ok
  end

  defp writes?(resource, tools),
    do: Enum.any?(tools, &(not &1.in_loop? and &1.target != Child.target(resource)))

  # --- the grant -----------------------------------------------------------

  defp hold(child_id, version, %{parent: parent} = order, opts) do
    with :ok <- alone(parent, order, opts),
         {:ok, called} <- Child.calls_made(parent, opts),
         {:ok, grant} <-
           carve(
             %{parent | tool_call_count: max(parent.tool_call_count, called)},
             version,
             order
           ),
         {:ok, _held} <-
           parent
           |> Ash.Changeset.for_update(:hold_grant, %{child_id: child_id, grant: grant}, opts)
           |> Ash.update(),
         do: {:ok, grant}
  end

  # Read after the parent, and the hold is refused when the parent has moved since: a child
  # started in between is seen. A child that ended may have left a call that was already being
  # made, or whose outcome is not known: its writing is not over.
  defp alone(parent, order, opts) do
    resource = parent.__struct__

    if writes?(resource, order.tools) do
      writers =
        resource
        |> Ash.Query.filter(parent_run_id == ^parent.id)
        |> Ash.Query.select([:status, :delegation])
        |> Ash.read!(opts)
        |> Enum.reject(&match?(%{"writes" => false}, &1.delegation))

      cond do
        Enum.any?(writers, &(&1.status not in Child.final())) ->
          refuse("another child that writes is still at work")

        open_call?(resource, Enum.map(writers, & &1.id), opts) ->
          refuse("a call of another child that writes has not finished")

        true ->
          :ok
      end
    else
      :ok
    end
  end

  defp open_call?(resource, run_ids, opts) do
    resource
    |> Info.invocation()
    |> Ash.Query.filter(run_id in ^run_ids and status in ^AshAgent.Invocation.open_statuses())
    |> Ash.exists?(opts)
  end

  defp carve(parent, version, order) do
    case Grant.carve(
           parent,
           limits(order.version),
           limits(version),
           order.asked,
           DateTime.utc_now()
         ) do
      {:ok, grant} -> {:ok, grant}
      {:error, reason} -> refuse(reason)
    end
  end

  defp limits(version),
    do: Map.new(version.limits || %{}, fn {key, value} -> {to_string(key), value} end)

  # --- the trace -----------------------------------------------------------

  # `version-trace_id-span_id-flags` (W3C Trace Context). What the host put on the child is
  # kept when it is in the parent's trace.
  defp traceparent(changeset, %{parent: parent, invocation: invocation}) do
    own = Ash.Changeset.get_attribute(changeset, :traceparent)
    above = invocation.traceparent || parent.traceparent
    if is_nil(above) or trace_id(own) == trace_id(above), do: own, else: above
  end

  defp trace_id(traceparent) when is_binary(traceparent),
    do: traceparent |> String.split("-") |> Enum.at(1)

  defp trace_id(_none), do: nil

  defp refuse(reason), do: {:error, Refusal.new(reason)}
end

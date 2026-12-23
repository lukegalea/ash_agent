# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Actions.Delegate do
  @moduledoc """
  The `delegate` action: starts one child run for the invocation that runs it, and answers
  with the dispatch that makes the invocation wait for it (`AshAgent.Delegation`).

  It checks what can be read off the parent: that the call is the parent's own (below), that
  the parent is waiting for it, that the tools asked for are the parent's, how deep it
  stands, and that the agent is one its root's mission admits (`AshAgent.Mission.Admission`).
  The child is then created through `start`, where `AshAgent.Delegation.Changes.Narrow` checks
  the version that was pinned, holds the grant on the parent and records the narrowing.

  The call is the parent's own when the action runs as its invocation
  (`AshAgent.Validations.Governed.verify/3`), and that invocation is for a call in the
  parent's journal: its key is the one the parent's step makes for that call, the turn of that
  step holds a call of that id with these arguments, which the step would have requested, and
  it executes as the parent does. Anyone who may request an invocation can write a run's id in
  it; only a run's step writes the run's journal.
  """

  use Ash.Resource.Actions.Implementation

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Delegation.{Binding, Child, Order, Refusal}
  alias AshAgent.ExecutionIdentity
  alias AshAgent.Invocation.{Dispatch, Executor, NoPrincipal}
  alias AshAgent.Mission.{Admission, Authority, Scope}
  alias AshAgent.Run.{Info, Journal, Stepper, Toolset}
  alias AshAgent.Storable
  alias AshAgent.Validations.Governed

  # The invocation's own deadline is the child's, and the time a step of it already claimed may
  # still take: the child is ended by its own deadline first, and reports that it was.
  @grace_seconds 600

  @system "ash_agent.run"

  @impl true
  def run(input, _opts, context) do
    resource = input.resource
    invocations = Info.invocation(resource)
    opts = [tenant: input.tenant, authorize?: false]

    with :ok <- Governed.verify(input, invocations, context.actor),
         {:ok, invocation} <- Ash.get(invocations, input.context.ash_agent.invocation_id, opts),
         {:ok, parent} <- parent(resource, invocation, opts),
         :ok <- own_call(parent, invocation),
         :ok <- waiting(parent),
         :ok <- first(resource, invocation, opts),
         {:ok, agent_version_id} <- bound(resource, invocation, input.arguments.agent),
         {:ok, version} <- version(resource, parent, opts),
         :ok <- undrifted(version),
         {:ok, toolset} <- toolset(resource, parent, version, opts),
         :ok <- called(parent, toolset, invocation, opts),
         {:ok, tools} <- tools(toolset, input.arguments.tools),
         :ok <- depth(resource, parent, version, tools),
         {:ok, scope} <- write_scope(resource, parent, tools, opts),
         :ok <- admitted(parent, input.arguments.agent, agent_version_id, opts),
         order = %Order{
           parent: parent,
           version: version,
           invocation: invocation,
           agent_version_id: agent_version_id,
           tools: tools,
           asked: asked(input.arguments),
           write_scope: scope
         },
         {:ok, child} <- start(input, order) do
      {:ok,
       Dispatch.new(
         effect_system: @system,
         effect_ref: child.id,
         deadline_at: DateTime.add(child.deadline_at, @grace_seconds, :second)
       )}
    end
  end

  defp parent(_resource, %{run_id: nil}, _opts), do: refuse("only an agent run can delegate")

  defp parent(resource, %{run_id: id}, opts) do
    case Ash.get(resource, id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} -> refuse("the run that asked does not exist")
      other -> other
    end
  end

  defp own_call(parent, %{step_seq: seq, tool_call_id: call_id} = invocation)
       when is_integer(seq) and is_binary(call_id) do
    with true <- invocation.invocation_key == Stepper.invocation_key(parent, seq, call_id),
         true <-
           ExecutionIdentity.identity(invocation.executing_principal) ==
             ExecutionIdentity.identity(parent.executing_principal) do
      :ok
    else
      false -> not_called()
    end
  end

  defp own_call(_parent, _invocation), do: not_called()

  defp not_called, do: refuse("the run did not make this call")

  defp called(parent, toolset, %{step_seq: seq} = invocation, opts) do
    with {:ok, steps} <- Journal.steps(parent, opts) do
      steps = Enum.filter(steps, &(&1.seq <= seq))
      if called?(parent, toolset, steps, invocation, opts), do: :ok, else: not_called()
    end
  end

  # `steps` end in the turn the invocation names. A call the step answered itself, because its
  # arguments did not read or because it was past the run's last, was never requested: its key
  # is free, and an invocation that takes it is someone else's.
  defp called?(parent, toolset, steps, invocation, opts) do
    %{step_seq: seq, tool_call_id: id} = invocation

    with %{role: :assistant, seq: ^seq} <- List.last(steps),
         {:ok, messages} <- Journal.messages(nil, steps),
         %{tool_calls: [_ | _] = calls} <- List.last(messages),
         %{} = call <- Enum.find(calls, &(Storable.mark(&1.id) == id)),
         %{} = tool <- Toolset.lookup(toolset, call.function.name),
         true <- tool.target == Child.target(parent.__struct__),
         false <- call.id in Child.calls_past_limit(parent, messages),
         {:ok, args} <- Toolset.request_args(tool, Toolset.sent(messages)[call.id]) do
      args == Executor.stored_args(invocation, opts)
    else
      _not_so -> false
    end
  end

  defp waiting(%{status: :waiting, blocked_on: :tools, cancel_requested_at: nil}), do: :ok
  defp waiting(_parent), do: refuse("the run is no longer waiting for this call")

  defp first(resource, invocation, opts) do
    if Child.find(resource, invocation.id, opts),
      do: refuse("this call already started a run"),
      else: :ok
  end

  defp bound(resource, invocation, agent) do
    case Binding.version_id(invocation, resource, agent) do
      nil -> refuse("this call is not bound to a version of #{inspect(agent)}")
      id -> {:ok, id}
    end
  end

  defp version(resource, parent, opts),
    do: Ash.get(Info.agent_version(resource), parent.agent_version_id, opts)

  # A tool that changed since the parent's version was published is not the one that was
  # approved. The run would end for it at its next claim, and gives nothing away before that.
  defp undrifted(version) do
    case Definition.check_pinned(version) do
      {:ok, _version} -> :ok
      {:error, _drifted} -> refuse("a tool of this agent changed since it was published")
    end
  end

  # What the parent may use now: its pinned version's tools as its principal has them today,
  # narrowed again when it is itself a child.
  defp toolset(resource, parent, version, opts) do
    case Info.execution_identity(resource).actor_for(parent) do
      {:ok, actor} ->
        {:ok, version |> Toolset.build(actor, opts[:tenant]) |> Child.narrow(parent)}

      {:error, reason} ->
        {:error, NoPrincipal.exception(reason: reason)}
    end
  end

  defp tools(toolset, names) do
    names = Enum.uniq(names)

    case Enum.reject(names, &Toolset.lookup(toolset, &1)) do
      [] -> {:ok, Enum.map(names, &Toolset.lookup(toolset, &1))}
      [name | _] -> refuse("#{inspect(name, printable_limit: 60)} is not one of your tools")
    end
  end

  defp depth(_resource, %{parent_run_id: nil}, _version, _tools), do: :ok

  # `Narrow` gave it `delegate` only because its version, which is pinned, just coordinates.
  defp depth(_resource, %{parent_run_id: id, root_run_id: id}, version, tools) do
    cond do
      version.status != :published ->
        refuse("a child run may delegate only while its version is the published one")

      not Enum.all?(tools, & &1.in_loop?) ->
        refuse("a child run may give its own child only tools that read")

      true ->
        :ok
    end
  end

  defp depth(_resource, _deeper, _version, _tools),
    do: refuse("a run this deep cannot delegate further")

  # The scope the parent is held to is the child's: a tool outside it is not the parent's to give.
  defp write_scope(resource, parent, tools, opts) do
    case Authority.scope(parent, opts) do
      {:ok, scope} ->
        case Enum.find(tools, &(not Scope.allows?(scope, resource, &1.resolved))) do
          nil -> {:ok, scope}
          tool -> refuse("#{tool.name} is outside the write scope of this mission")
        end

      {:error, :mission_not_approved} ->
        refuse("the approval of this run's mission no longer holds")

      {:error, error} ->
        {:error, error}
    end
  end

  # The agents the root's mission admits bound the whole tree: a run may start only those, and a
  # pinned one only at its pin.
  defp admitted(parent, agent, version_id, opts) do
    case Authority.admitted_agents(parent, opts) do
      {:ok, admitted} ->
        cond do
          Admission.admits?(admitted, agent, version_id) ->
            :ok

          admitted == [] ->
            refuse("this mission admits no agent to delegate to")

          Admission.entry(admitted, agent) ->
            refuse(
              "this mission admits #{agent} only at the version it pins, not the one this call " <>
                "is for"
            )

          true ->
            refuse("#{agent} is outside the agents this mission admits")
        end

      {:error, :mission_not_approved} ->
        refuse("the approval of this run's mission no longer holds")

      {:error, error} ->
        {:error, error}
    end
  end

  defp asked(arguments) do
    for key <- [:prompt_tokens, :output_tokens, :tool_calls, :seconds],
        amount = arguments[key],
        into: %{},
        do: {Atom.to_string(key), amount}
  end

  defp start(input, order) do
    %{parent: parent, invocation: invocation} = order
    lineage = [:invocation_id, :invocation_key, :run_id, :step_seq, :tool_call_id]

    case Info.execution_identity(input.resource).requester_for(parent) do
      {:ok, requester} ->
        input.resource
        |> Ash.Changeset.for_create(
          :start,
          %{
            agent: input.arguments.agent,
            input: input.arguments.task,
            variables: input.arguments.variables,
            run_key: "delegate:#{invocation.id}",
            subject_type: parent.subject_type,
            subject_id: parent.subject_id
          },
          actor: requester,
          tenant: input.tenant,
          authorize?: true,
          context: %{
            ash_agent: Map.take(input.context.ash_agent, lineage),
            ash_agent_delegation: order
          }
        )
        |> Ash.Changeset.handle_errors(fn _changeset, error -> refusal(error) end)
        |> Ash.create()
        |> case do
          {:ok, child} -> {:ok, child}
          {:error, error} -> {:error, refusal(error)}
        end

      {:error, reason} ->
        {:error, NoPrincipal.exception(reason: reason)}
    end
  end

  # What `start` found wrong with the request (no such agent, a variable without a value) is
  # told to the model that made it. Everything else keeps its class. It is also asked of each
  # error as it is added: one found inside the transaction leaves by rolling it back, not as
  # the result of the create.
  defp refusal(%{class: :invalid} = error) do
    errors = Map.get(error, :errors) || [error]

    if Enum.any?(errors, &is_struct(&1, AshAgent.BusinessError)) or Refusal.stale?(error),
      do: error,
      else: Refusal.new(Enum.map_join(errors, "; ", &reason/1))
  end

  defp refusal(error), do: error

  defp reason(%{field: field, message: message, vars: vars})
       when not is_nil(field) and is_binary(message) do
    Enum.reduce(vars || [], "#{field} #{message}", fn {key, value}, text ->
      if String.contains?(text, "%{#{key}}"),
        do: String.replace(text, "%{#{key}}", to_string(value)),
        else: text
    end)
  end

  defp reason(error), do: Exception.message(error)

  defp refuse(reason), do: {:error, Refusal.new(reason)}
end

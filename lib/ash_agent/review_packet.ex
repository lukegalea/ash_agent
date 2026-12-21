# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacket do
  @moduledoc """
  The pure part of what a reviewer is shown about an invocation that waits for approval: the
  sections, and the rules that turn what a host has already read into each of them. It reads
  nothing and writes nothing. The host reads its invocation, its trace, its tasks and its
  audit log as the viewer, and hands the results here; two hosts that read differently show
  the same packet from the same facts.

    * **target**: the action that would run and what its effects declaration says
      (`target/2`).
    * **reason**: why the request was made, in the requester's own words. It is a claim to
      check, never a fact, and binds nothing.
    * **arguments**: the request's arguments, named and typed by the target's input schema
      (the one a model is shown, `AshAi.Tool.Schema.for_action/3`), with the subject's key for
      an update or a destroy. A sensitive input is named and its value is `:sensitive`
      (`arguments/3`, `sensitive_inputs/2`).
    * **edits**: what the run wrote (`AshAgent.ReviewPacket.EditSet`).
    * **digest**: the digest an approval binds.
    * **currency**: whether the approval would still bind the request now (`currency/2`):
      `{:current, nil}`, `{:stale, reason}`, `{:decided, status}` once the row has moved on, or
      `{:unknown, why}`. Whatever cannot be established is unknown, never current.
    * **evidence** and **decisions**: what the request's trace holds (`evidence/3`,
      `decisions/2`). A trace that could not be read whole makes the section incomplete,
      never empty.
    * **due** and **escalation** (`due/2`, `AshAgent.ReviewPacket.Escalation`), and
      **questions** (`AshAgent.ReviewPacket.Escalation.questions/2`).

  A section a reader may not see is `:unreadable`, never empty (`unreadable/2`).
  """

  alias AshAgent.Invocation.Target

  @sections [
    :target,
    :reason,
    :arguments,
    :edits,
    :digest,
    :currency,
    :evidence,
    :decisions,
    :due,
    :escalation,
    :questions
  ]

  @doc "The packet's sections, in the order a reviewer reads them."
  @spec sections() :: [atom()]
  def sections, do: @sections

  @doc """
  A section of a packet whose request the reader may not read: `:unreadable`, never empty or
  current. Currency is `{:unknown, :unreadable}` and `due` carries only the task's own due
  time. The escalation section is about the task, not the request: the host reads it as it
  always does.
  """
  @spec unreadable(atom(), map()) :: term()
  def unreadable(:currency, _task), do: {:unknown, :unreadable}
  def unreadable(:due, task), do: %{due_at: task.due_at, expires_at: nil}
  def unreadable(_section, _task), do: :unreadable

  # --- target and arguments -------------------------------------------------------

  @doc """
  The target section for `invocation` (its `target` name and `effects`), given what
  `AshAgent.Invocation.Target.resolve/1` made of the name.
  """
  @spec target(map(), {:ok, %{resource: module(), action: map()}} | {:error, term()}) :: map()
  def target(invocation, {:ok, %{resource: resource, action: action}}),
    do: %{
      name: invocation.target,
      resource: resource,
      action: action.name,
      effect: invocation.effects
    }

  def target(invocation, {:error, _unresolvable}),
    do: %{name: invocation.target, resource: nil, action: nil, effect: invocation.effects}

  @doc """
  The arguments section: the stored `args` of a request to `action` of `resource`, named and
  typed by the action's tool schema. `{:ok, [%{name:, type:, description:, value:}]}`, the
  subject's key first; `:unreadable` when the schema cannot be opened.
  """
  @spec arguments(map(), Ash.Resource.t(), map()) :: {:ok, [map()]} | :unreadable
  def arguments(args, resource, action) do
    args = stringify(args)
    {keys_schema, properties} = schema(AshAi.Tool.Schema.for_action(nil, resource, action))
    sensitive = sensitive_inputs(resource, action)

    declared =
      for {name, property} <- properties do
        %{
          name: name,
          type: property_value(property, :type),
          description: property_value(property, :description),
          value: if(name in sensitive, do: :sensitive, else: Map.get(args, name))
        }
      end

    # The subject's key, which is not an input: an update or a destroy names its record.
    keys =
      for {name, value} <- args, not Map.has_key?(properties, name) do
        %{
          name: name,
          type: property_value(Map.get(keys_schema, name), :type),
          description: nil,
          value: value
        }
      end

    {:ok, Enum.sort_by(keys, & &1.name) ++ Enum.sort_by(declared, & &1.name)}
  rescue
    _cannot_open -> :unreadable
  end

  # A tool's schema names the subject's key at the top and the action's inputs under
  # `input`.
  defp schema(schema) do
    {input, keys} = schema |> property_value(:properties) |> stringify() |> Map.pop("input")
    {keys, input |> property_value(:properties) |> stringify()}
  end

  defp stringify(map) when is_map(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_none), do: %{}

  @doc """
  The inputs of the target named `target` that it marks sensitive (an argument, or an accepted
  attribute), as strings: they are named, never shown. `:all` when the target no longer
  resolves, so nothing about it can be shown as safe.
  """
  @spec sensitive_inputs(String.t()) :: [String.t()] | :all
  def sensitive_inputs(target) do
    case Target.resolve(target) do
      {:ok, %{resource: resource, action: action}} -> sensitive_inputs(resource, action)
      {:error, _unresolvable} -> :all
    end
  end

  @doc "The inputs of `action` of `resource` that it marks sensitive, as strings."
  @spec sensitive_inputs(Ash.Resource.t(), map()) :: [String.t()]
  def sensitive_inputs(resource, action) do
    # A generic action accepts no attributes: only its arguments can be sensitive.
    accepted =
      (Map.get(action, :accept) || [])
      |> Enum.map(&Ash.Resource.Info.attribute(resource, &1))
      |> Enum.reject(&is_nil/1)

    for %{sensitive?: true, name: name} <- action.arguments ++ accepted, do: to_string(name)
  end

  defp property_value(property, key) when is_map(property),
    do: Map.get(property, key) || Map.get(property, to_string(key))

  defp property_value(_property, _key), do: nil

  # --- currency -------------------------------------------------------------------

  @pending [:awaiting_approval, :request_info]

  @doc """
  Whether the approval `invocation` waits for would still bind it now: `{:current, nil}`,
  `{:stale, reason}`, `{:decided, status}` for a row that has moved on, or `{:unknown, why}`.

  `stale_reason` is the host's check, called with the invocation: the reason the bound request
  no longer holds, or `nil`. It runs only for an invocation that is still pending and has a
  bound digest. A check that raises leaves the answer unknown (`{:unknown, :unchecked}`).
  """
  @spec currency(map() | nil, (map() -> term() | nil)) ::
          {:current | :stale | :decided | :unknown, term()}
  def currency(%{status: :stale} = invocation, _stale_reason),
    do: {:stale, invocation.error_code || :unknown}

  def currency(%{status: status, approval_digest: digest} = invocation, stale_reason)
      when status in @pending do
    if is_binary(digest) and digest != "" do
      case stale_reason.(invocation) do
        nil -> {:current, nil}
        reason -> {:stale, reason}
      end
    else
      {:unknown, :unbound}
    end
  rescue
    _check_failed -> {:unknown, :unchecked}
  end

  def currency(%{status: status}, _stale_reason) when is_atom(status) and not is_nil(status),
    do: {:decided, status}

  def currency(_unknown, _stale_reason), do: {:unknown, :unreadable}

  # --- evidence and decisions, from a trace -----------------------------------------

  @observations [:judgment, :case_result]

  @typedoc """
  A trace as a host read it: `{:ok, entries, reports}`, where each entry is a map with `kind`,
  `source`, `source_ref`, and (for a decision) `definition_ref`, `summary` and `status`, and
  each report a map with `source` and `status`; or `{:unknown, why}` when it could not be read.
  """
  @type trace :: {:ok, [map()], [map()]} | {:unknown, atom()}

  @doc """
  The evidence references behind `invocation` from its `trace`: `{:ok, refs}` when every source
  (`source_names`, the sources the host reads) was read whole, or `{:incomplete, refs, why}`
  when the trace could not establish all of it. A source that could not be read leaves a gap,
  never an absence. The work the request belongs to is cited only where the trace holds it.
  """
  @spec evidence(map(), trace(), [atom()]) ::
          {:ok, [String.t()]} | {:incomplete, [String.t()], term()}
  def evidence(invocation, trace, source_names) do
    subject =
      for %{"resource" => resource, "id" => id} = precondition <- invocation.preconditions || [],
          do: subject_ref(short(resource), id, precondition)

    case trace do
      {:ok, entries, reports} ->
        observed =
          for %{kind: :observation, source: source, source_ref: ref} <- entries,
              source in @observations,
              do: ref

        read_whole(
          subject ++ held_parents(invocation, entries) ++ observed,
          reports,
          source_names
        )

      {:unknown, why} ->
        {:incomplete, subject, why}
    end
  end

  # A call to start another agent is bound to that agent's version
  # (`AshAgent.Delegation.Binding`): the approver is shown which one.
  defp subject_ref(_resource, _id, %{"agent" => agent, "version" => version}),
    do: "agent:#{agent}@#{version}"

  defp subject_ref(resource, id, precondition),
    do: "#{resource}:#{id}@#{precondition["version_number"]}"

  # Every source bears on evidence: any one not read whole leaves it incomplete.
  defp read_whole(refs, reports, source_names) do
    case unread(reports, source_names, fn _source -> true end) do
      [] -> {:ok, refs}
      unread -> {:incomplete, refs, {:unread, unread}}
    end
  end

  # The work the request belongs to, cited only where the viewer's trace holds it.
  defp held_parents(invocation, entries) do
    read = MapSet.new(entries, & &1.source_ref)

    [
      invocation.run_id && "run:#{invocation.run_id}",
      invocation.process_instance_id && "process_instance:#{invocation.process_instance_id}",
      invocation.parent_invocation_id && "invocation:#{invocation.parent_invocation_id}"
    ]
    |> Enum.filter(&(is_binary(&1) and MapSet.member?(read, &1)))
  end

  @doc """
  The decisions evaluated for the request, from its `trace`: `{:ok, decisions}` when the
  decision records (source `:evaluation`) were read whole (an empty list then means none was
  evaluated), `{:incomplete, decisions, why}` when they were not, so the reviewer is never
  told no decision exists when it could not be read.
  """
  @spec decisions(trace(), [atom()]) :: {:ok, [map()]} | {:incomplete, [map()], term()}
  def decisions({:ok, entries, reports}, source_names) do
    decisions =
      for %{kind: :decision, source: :evaluation} = entry <- entries do
        %{definition_ref: entry.definition_ref, summary: entry.summary, status: entry.status}
      end

    case unread(reports, source_names, &(&1 == :evaluation)) do
      [] -> {:ok, decisions}
      unread -> {:incomplete, decisions, {:unread, unread}}
    end
  end

  def decisions({:unknown, why}, _source_names), do: {:incomplete, [], why}

  # The sources a trace did not read whole (`:more` included: the rest is unread too), among
  # those `relevant?` says matter, plus any source missing from the reports.
  defp unread(reports, source_names, relevant?) do
    reported = MapSet.new(reports, & &1.source)

    missing =
      for name <- source_names,
          relevant?.(name),
          not MapSet.member?(reported, name),
          do: name

    failed =
      for %{source: source, status: status} <- reports,
          relevant?.(source),
          status != :complete,
          do: source

    failed ++ missing
  end

  # --- due -----------------------------------------------------------------------------

  @doc "The due section: the task's `due_at` and the approval window's end."
  @spec due(map(), map()) :: %{due_at: term(), expires_at: term()}
  def due(task, invocation),
    do: %{due_at: task.due_at, expires_at: invocation.approval_expires_at}

  defp short(resource) when is_binary(resource),
    do: resource |> String.split(".") |> List.last()

  defp short(resource), do: inspect(resource)
end

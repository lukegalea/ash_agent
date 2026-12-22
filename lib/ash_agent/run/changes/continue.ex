# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Continue do
  @moduledoc """
  The `continue` action's work: a new run that carries on from a run that has ended, with a
  person's note as its next turn. The run it continues stays as it is.

  `decide :repair` sends a run waiting on review back with a note. A run its done-condition
  completed, or one that failed, is final, and a person who reads its work and finds a flaw
  its checks missed continues it instead: the new run is a child of the ended one
  (`continued_from_id`), and everything recorded about the ended run (its status, answer,
  verdict, journal, tool calls and lineage events) stands.

  ## What is refused

  The ended run is read as the actor, so one the actor cannot read is refused like one that
  does not exist. Then the continuation is refused, and nothing is written, when:

    * the run has not ended as `:completed` or `:failed`. A run that is `:queued`,
      `:running` or `:waiting` is still under way (one waiting on review is decided with
      `decide`, a paused one resumed with `resume`); a cancelled one was stopped by a person;
    * another run started it (`AshAgent.Delegation`): its tools and budget were a share of
      that run's, which a continuation would not be held to. Continue the run that delegated;
    * its repair count would pass its version's `max_repairs`, the bound every repair turn of
      the run is held to: the continuation is a repair turn too, so its `repair_count` is the
      ended run's plus one;
    * its conversation can no longer be read (`AshAgent.Run.Journal.messages/2`);
    * the actor is not a person acting as themselves (`AshAgent.Mission.Person`);
    * `start` refuses it: it is started as `start` starts a run, with the actor as the person
      starting it (`AshAgent.Run.Changes.Start`).

  ## What it carries

  The continuation pins the ended run's agent version (a version that has drifted since is
  refused, as at any start), and works under the same mission, which must still be approved
  for that version, drawing its envelope from what the mission has free. It takes the ended
  run's `mode`, `fixtures`, `variables`, `origin`, `correlation_id` and subject (the record
  it is about, such as the workspace it worked in), and its `tainted?`: the conversation it
  carries holds whatever the ended run took in.

  Its journal is the ended run's conversation, copied step by step: the ended run's `input`
  first, as a user turn, then each of its steps, then the note as the next user turn. Its own
  `input` is empty, so a host that seals content at rest seals the copy as it seals any step.
  A tool call the ended run made and never read the result of is answered, before the note,
  as having no known outcome: whatever it did stands, and the model is told to check before
  calling it again.

  Its counters, budget, deadline and verdict are its own, as for any run: its version's limits
  apply afresh, its answer is judged by the same done-condition, and it has its own lineage
  `START` and, when it delegates, its own children. Its first step is enqueued in the same
  transaction.
  """

  use Ash.Resource.Change

  alias AshAgent.Delegation.Child
  alias AshAgent.Mission.Person
  alias AshAgent.Run.Changes.{RecordStep, Start}
  alias AshAgent.Run.{Info, Journal}

  @continuable [:completed, :failed]

  @unknown_outcome "no result was recorded for this call before the run ended, so its outcome is " <>
                     "not known: check whether it took effect before you call it again"

  @impl true
  def change(changeset, opts, context) do
    with {:ok, run} <- ended_run(changeset, context),
         :ok <- continuable(run),
         {:ok, version} <- version(changeset, run),
         :ok <- within_repairs(run, version) do
      changeset
      |> carry(run)
      |> Ash.Changeset.before_action(&person(&1, context))
      |> Ash.Changeset.before_action(&journal(&1, run))
      |> Ash.Changeset.after_action(&seed(&1, &2, context))
      |> Start.change(opts, context)
    else
      :unnamed -> changeset
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  # --- the run it continues ----------------------------------------------------

  defp ended_run(changeset, context) do
    case Ash.Changeset.get_argument(changeset, :run_id) do
      # The argument's `allow_nil? false` says so.
      nil -> :unnamed
      id -> read_run(changeset, context, id)
    end
  end

  defp read_run(changeset, context, id) do
    case Ash.get(
           changeset.resource,
           id,
           Ash.Context.to_opts(context, tenant: changeset.tenant, not_found_error?: false)
         ) do
      {:ok, nil} -> refuse("no such run")
      {:ok, run} -> {:ok, run}
      {:error, error} -> {:error, error}
    end
  end

  defp continuable(%{status: status}) when status not in @continuable,
    do:
      refuse(
        "only a run that has completed or failed is continued; this one is #{status}" <>
          hint(status)
      )

  defp continuable(run) do
    if Child.child?(run),
      do: refuse("a run another run started is continued through the run that started it"),
      else: :ok
  end

  defp hint(:waiting), do: ": decide it, or resume it"
  defp hint(_status), do: ""

  defp version(changeset, run) do
    case changeset.resource
         |> Info.agent_version()
         |> Ash.get(run.agent_version_id,
           tenant: changeset.tenant,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, nil} -> refuse("its agent version no longer exists")
      {:ok, version} -> {:ok, version}
      {:error, error} -> {:error, error}
    end
  end

  defp within_repairs(run, version) do
    max = max_repairs(version)

    if run.repair_count + 1 > max,
      do:
        refuse(
          "it has had #{run.repair_count} of the #{max} repair turns its version allows " <>
            "(max_repairs)"
        ),
      else: :ok
  end

  defp max_repairs(version) do
    limits = Map.new(version.limits || %{}, fn {key, value} -> {to_string(key), value} end)
    limits["max_repairs"] || 0
  end

  # --- the new run ---------------------------------------------------------

  defp carry(changeset, run) do
    changeset
    |> Ash.Changeset.set_context(%{ash_agent_continue: run})
    |> Ash.Changeset.force_change_attributes(%{
      continued_from_id: run.id,
      repair_count: run.repair_count + 1,
      mode: run.mode,
      fixtures: run.fixtures,
      variables: Journal.value(run, :variables, tenant: changeset.tenant),
      origin: run.origin,
      subject_type: run.subject_type,
      subject_id: run.subject_id,
      mission_id: run.mission_id,
      tainted?: run.tainted?
    })
    |> keep(:correlation_id, run.correlation_id)
  end

  defp keep(changeset, field, value) do
    if is_nil(Ash.Changeset.get_attribute(changeset, field)),
      do: Ash.Changeset.force_change_attribute(changeset, field, value),
      else: changeset
  end

  defp person(changeset, context) do
    identity = Info.execution_identity(changeset.resource)

    Person.require(changeset, identity, context, "continue a run", fn changeset, _ ->
      changeset
    end)
  end

  # The ended run's journal, read in the transaction that writes the continuation. A final run
  # takes no more steps, so it is the journal the person read.
  defp journal(%{valid?: false} = changeset, _run), do: changeset

  defp journal(changeset, run) do
    opts = [tenant: changeset.tenant]
    note = Ash.Changeset.get_argument(changeset, :note)
    input = Journal.value(run, :input, opts)

    with {:ok, steps} <- Journal.steps(run, opts),
         {:ok, messages} <- readable(input, steps) do
      seeded =
        opening(input) ++
          Enum.map(steps, &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])) ++
          unanswered(messages) ++ [Journal.user_step(note)]

      changeset
      |> Ash.Changeset.force_change_attribute(:step_seq, length(seeded))
      |> Ash.Changeset.put_context(:ash_agent_continue_steps, seeded)
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp readable(input, steps) do
    case Journal.messages(input, steps) do
      {:ok, messages} -> {:ok, messages}
      :unreadable -> refuse("its conversation can no longer be read")
    end
  end

  defp opening(input) when is_binary(input) and input != "", do: [Journal.user_step(input)]
  defp opening(_none), do: []

  defp unanswered(messages) do
    for call <- AshAi.ToolLoop.pending_tool_calls(messages) do
      call.id
      |> AshAgent.Storable.mark()
      |> Journal.tool_result(Jason.encode!(%{error: @unknown_outcome}))
      |> Journal.step(nil)
    end
  end

  defp seed(changeset, run, context) do
    steps = changeset.context[:ash_agent_continue_steps] || []

    with :ok <- RecordStep.append(changeset, context, run, 0, steps),
         do: {:ok, run}
  end

  defp refuse(message),
    do: {:error, Ash.Error.Changes.InvalidArgument.exception(field: :run_id, message: message)}
end

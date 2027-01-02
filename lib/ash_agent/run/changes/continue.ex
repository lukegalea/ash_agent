# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Continue do
  @moduledoc """
  The `continue` action's work: a new run that carries on from a run that has ended, with a
  person's note as its next turn. The run it continues stays as it is.

  `decide :repair` sends a run waiting on review back with a note. A run its done-condition
  completed, or one that failed, is final, and a person who reads its work and finds a flaw
  its checks missed continues it instead: the continuation names the run it continues in
  `continued_from_id`, and everything recorded about the ended run (its status, answer,
  verdict, journal, tool calls and lineage events) stands.

  ## What is refused

  The ended run is read as the actor, so one the actor cannot read is refused like one that
  does not exist. Then the continuation is refused, and nothing is written, when:

    * the run has not ended as `:completed` or `:failed`. A run that is `:queued`,
      `:running` or `:waiting` is still under way (one waiting on review is decided with
      `decide`, a paused or parked one resumed with `resume`); a cancelled one was stopped by
      a person;
    * another run started it (`AshAgent.Delegation`): its tools and budget were a share of
      that run's, which a continuation would not be held to. Continue the run that delegated;
    * it has been continued already. A run is continued once, so a second submit, or two people
      acting at once, start one run and not two in the same workspace: the run's identity on
      `continued_from_id` refuses the second of two that race. To carry on again, continue the
      latest continuation;
    * the actor may not read all of what it carries: every step of its journal, its `input`
      and `variables`, the invocation of each call it answers (below), and the run a `delegate`
      call started, whose report is the answer. They are read as the
      actor, since the copy is theirs to read, and one that is hidden refuses the continuation:
      it never carries a shortened conversation. So on a host with policies `continue` asks for
      read on the steps as well as whatever it asks for on the run. A child's report is its own
      output. What the child took into it from a run it started in turn is the child's to tell,
      and that run is not asked about;
    * its conversation can no longer be read by anyone (`AshAgent.Run.Journal.messages/2`);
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
  A tool call the ended run made and never read the result of is answered before the note.
  When its invocation has finished (the run failed, say at its deadline, before its next step
  read the result), the answer is the one a step would have read
  (`AshAgent.Run.Stepper`: the recorded result, checked by `AshAgent.Run.ToolResult`, or why
  it did not run), and a result from outside taints the continuation. Otherwise, a call whose
  invocation is still open or that has none, it is answered as having no known outcome:
  whatever it did stands, and the model is told to check before calling it again. The journal
  and the invocations are read, and the results checked, before the continuation's
  transaction opens.

  Its counters, budget, deadline and verdict are its own, as for any run: its version's limits
  apply afresh, `max_repairs` included (its `repair_count` starts at 0, so a run its
  done-condition failed as `"criteria_not_met"` gets its repair turns again), and so does
  `max_parks` (its `park_count` starts at 0: its host may park it for a person, who resumes it,
  as any run). Its answer is judged by the same done-condition, and it has its own lineage
  `START` and, when it delegates, its own children. Its first step is enqueued in the same
  transaction.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.Delegation.Child
  alias AshAgent.Mission.Person
  alias AshAgent.Run.Changes.{RecordStep, Start}
  alias AshAgent.Run.{Info, Journal, Stepper, Toolset}
  alias AshAgent.Sealed

  @continuable [:completed, :failed]

  @unknown_outcome "no result was recorded for this call before the run ended, so its outcome is " <>
                     "not known: check whether it took effect before you call it again"

  @impl true
  def change(changeset, opts, context) do
    with {:ok, run} <- ended_run(changeset, context),
         :ok <- continuable(run),
         :ok <- not_continued(changeset, run),
         {:ok, version} <- version(changeset, run),
         {:ok, variables} <- seen(run, :variables, reading(changeset, context)) do
      changeset
      |> carry(run, variables, context)
      |> Ash.Changeset.before_transaction(&person(&1, context))
      |> Ash.Changeset.before_transaction(&journal(&1, run, version, context))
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
      {:ok, run} -> shown(run)
      {:error, error} -> {:error, error}
    end
  end

  # What a continuation takes from the ended run's row, or is decided by.
  @read [
    :status,
    :agent_version_id,
    :executing_principal,
    :parent_run_id,
    :mode,
    :fixtures,
    :origin,
    :subject_type,
    :subject_id,
    :mission_id,
    :tainted?,
    :correlation_id,
    :step_seq
  ]

  # A field policy of the host's leaves a hidden field in the row it answers with.
  defp shown(run) do
    case Enum.find(@read, &match?(%Ash.ForbiddenField{}, Map.get(run, &1))) do
      nil -> {:ok, run}
      field -> hidden("its #{field}")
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

  # A run is continued once. This reads past the actor's policies, so a continuation the actor
  # cannot read still counts; the identity on `continued_from_id` refuses a second that races.
  defp not_continued(changeset, run) do
    changeset.resource
    |> Ash.Query.filter(continued_from_id == ^run.id)
    |> Ash.exists(tenant: changeset.tenant, authorize?: false)
    |> case do
      {:ok, false} -> :ok
      {:ok, true} -> refuse("it has been continued already: continue its latest continuation")
      {:error, error} -> {:error, error}
    end
  end

  # --- the new run ---------------------------------------------------------

  # What the ended run holds is read as the actor.
  defp reading(changeset, context),
    do: Ash.Context.to_opts(context, tenant: changeset.tenant)

  defp seen(run, field, opts) do
    case Journal.value(run, field, opts) do
      %Ash.ForbiddenField{} -> hidden("its #{field}")
      value -> {:ok, value}
    end
  end

  defp carry(changeset, run, variables, context) do
    changeset
    |> Ash.Changeset.set_context(%{ash_agent_continue: run})
    |> Ash.Changeset.force_change_attributes(%{
      continued_from_id: run.id,
      mode: run.mode,
      fixtures: run.fixtures,
      origin: run.origin,
      subject_type: run.subject_type,
      subject_id: run.subject_id,
      mission_id: run.mission_id,
      tainted?: run.tainted?
    })
    |> Sealed.put(:variables, variables, context)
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

  # The ended run's journal, read as the actor before the transaction that writes the continuation opens: a
  # final run takes no more steps, so it is the journal the person read, and the results it
  # never read are checked (`AshAgent.Run.ToolResult`, which may ask a judge) with no
  # transaction held open.
  defp journal(%{valid?: false} = changeset, _run, _version, _context), do: changeset

  defp journal(changeset, run, version, context) do
    opts = reading(changeset, context)
    note = Ash.Changeset.get_argument(changeset, :note)

    with {:ok, input} <- seen(run, :input, opts),
         {:ok, steps} <- steps(run, opts),
         {:ok, messages} <- readable(input, steps),
         {:ok, answers, tainted?} <- unanswered(run, version, messages, steps, opts) do
      seeded =
        opening(input) ++
          Enum.map(steps, &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])) ++
          answers ++ [Journal.user_step(note)]

      changeset
      |> Ash.Changeset.force_change_attribute(:step_seq, length(seeded))
      |> then(
        &if(tainted?, do: Ash.Changeset.force_change_attribute(&1, :tainted?, true), else: &1)
      )
      # A function, so that a changeset shown in an error or a log does not show the
      # conversation.
      |> Ash.Changeset.put_context(:ash_agent_continue_steps, fn -> seeded end)
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp steps(run, opts) do
    case Journal.steps_as(run, opts) do
      :forbidden -> hidden("all of its steps")
      answer -> answer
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

  # The calls the ended run made and never read: each is answered as its next step would have
  # answered it when its invocation has finished, and as having no known outcome otherwise.
  defp unanswered(run, version, messages, steps, opts) do
    case AshAi.ToolLoop.pending_tool_calls(messages) do
      [] ->
        {:ok, [], false}

      calls ->
        answer = answerer(run, version, steps, opts)

        calls
        |> Enum.reduce_while({:ok, [], false}, fn call, {:ok, answers, tainted?} ->
          id = AshAgent.Storable.mark(call.id)

          case answer.(id, call.name) do
            {:error, error} ->
              {:halt, {:error, error}}

            {content, taints?} ->
              step = Journal.step(Journal.tool_result(id, content), nil)
              {:cont, {:ok, [step | answers], tainted? or taints?}}
          end
        end)
        |> case do
          {:ok, answers, tainted?} -> {:ok, Enum.reverse(answers), tainted?}
          refused -> refused
        end
    end
  end

  defp answerer(run, version, steps, opts) do
    unknown = {Jason.encode!(%{error: @unknown_outcome}), false}
    machinery = [tenant: opts[:tenant]]

    case Info.execution_identity(run.__struct__).actor_for(run) do
      {:ok, actor} ->
        toolset = Toolset.build(version, actor, opts[:tenant])
        seqs = Journal.call_seqs(steps)

        fn id, name ->
          with %{in_loop?: false} = tool <- Toolset.lookup(toolset, name),
               row <- Stepper.call_invocation(run, Map.get(seqs, id), id, machinery),
               true <- Stepper.final_invocation?(row) do
            # The answer is the actor's to read from now on.
            if sees?(row, opts) and Child.seen?(run, row, opts),
              do: Stepper.recorded_answer(run, row, tool, actor, machinery),
              else: hidden("the results of all its tool calls")
          else
            _not_finished -> unknown
          end
        end

      {:error, _no_actor} ->
        fn _id, _name -> unknown end
    end
  end

  # Whether the actor may read an invocation, and what it answered with.
  defp sees?(%resource{id: id}, opts) do
    case Ash.get(resource, id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, %{} = row} ->
        not Enum.any?(
          [:result, :rejection_details],
          &match?(%Ash.ForbiddenField{}, Journal.value(row, &1, opts))
        )

      _hidden ->
        false
    end
  end

  defp seed(changeset, run, context) do
    steps = changeset.context.ash_agent_continue_steps.()

    with :ok <- RecordStep.append(changeset, context, run, 0, steps),
         do: {:ok, run}
  end

  defp hidden(what), do: refuse("you cannot read #{what}, which a continuation copies")

  defp refuse(message),
    do: {:error, Ash.Error.Changes.InvalidArgument.exception(field: :run_id, message: message)}
end

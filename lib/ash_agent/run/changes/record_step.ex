# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.RecordStep do
  @moduledoc """
  The `record_step` action's work, after its filter on the claimed epoch.

  The update is also filtered on the `step_seq` the caller read, so an append from a
  stale copy of the run matches no row and is refused with `StaleRecord`, as is any
  append from a worker whose lease was taken over or whose run was cancelled. Nothing
  below then happens: the run, its new steps and its new invocations commit together or
  not at all.

  In the same transaction, after the run's row is written:

    * each of `steps` is appended to the host's step resource (`append`), numbered from
      the run's `step_seq`;
    * each of `invocations` is requested through the host's invocation resource
      (`invoke`), keyed `run:<run id>:<step seq>:<tool call id>` with the run as its
      parent, as the actor `c:AshAgent.ExecutionIdentity.requester_for/1` builds. Each
      row must execute as the run does: an invocation whose `executing_principal` is
      not the run's is refused, and the record with it;
    * a run left `queued` has its next `:step` job enqueued (one left `waiting` is woken
      by what it waits on); a run that `failed` has its tool calls that have not started
      cancelled.

  A step that took in a result from outside (`tainted`) marks the run `tainted?`. A step of
  a run under a mission may also record that it gave the run its self-check turn
  (`self_checked`), and its done-condition's `verdict`. A turn of the model among `steps`
  starts `claims_since_turn` over, and so does a park (`parks`): the claim that parked the run
  did not die, it recorded what came of it. What a call used is recorded by `settle`.

  `outcome` moves the run: `:running` (it carries on: only messages are appended, and
  `lease_for` renews the lease under the same epoch),
  `:queued`, `:waiting` (on `blocked_on`), `:completed` (with `output`) or `:failed`
  (with `failure_class` and `error_code`, and with `blocked_reason` when it failed rather
  than park once more). The counters add up what the step did. A step
  that parks the run (`parks`) waits on a park reason with `blocked_reason`, `park_kind` and
  `park_evidence`, and records when in `parked_at`. A host may seal `blocked_reason`,
  `park_evidence` and `verdict` as it does `output` (`AshAgent.Sealed`).
  """

  use Ash.Resource.Change

  require Ash.Expr

  alias AshAgent.ExecutionIdentity
  alias AshAgent.Run.{Enqueue, Info, Stepper}
  alias AshAgent.Sealed

  # The arguments the action names as the attributes they are written to.
  @content [:blocked_reason, :park_evidence, :verdict]

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data
    steps = Ash.Changeset.get_argument(changeset, :steps) || []
    outcome = Ash.Changeset.get_argument(changeset, :outcome)
    arg = &Ash.Changeset.get_argument(changeset, &1)

    {content, state} = outcome |> state_attributes(changeset) |> Map.split(@content)

    content =
      if arg.(:verdict), do: Map.put(content, :verdict, arg.(:verdict)), else: content

    changeset
    |> Ash.Changeset.filter(Ash.Expr.expr(step_seq == ^data.step_seq))
    |> AshStateMachine.transition_state(outcome)
    |> Ash.Changeset.force_change_attributes(
      %{
        step_seq: data.step_seq + length(steps),
        step_count: data.step_count + arg.(:model_calls),
        tool_call_count: data.tool_call_count + arg.(:tool_calls),
        repair_count: data.repair_count + arg.(:repairs),
        park_count: data.park_count + arg.(:parks),
        prompt_fingerprint: arg.(:prompt_fingerprint) || data.prompt_fingerprint
      }
      |> Map.merge(if turn?(steps) or arg.(:parks) > 0, do: %{claims_since_turn: 0}, else: %{})
      |> Map.merge(if arg.(:self_checked), do: %{self_checked?: true}, else: %{})
      |> Map.merge(state)
      |> Map.merge(if arg.(:tainted), do: %{tainted?: true}, else: %{})
    )
    |> Sealed.drop(@content)
    |> Sealed.put_all(content, context)
    |> Ash.Changeset.after_action(fn changeset, run ->
      with :ok <- append(changeset, context, run, data.step_seq, steps),
           :ok <- invoke(changeset, context, run, arg.(:invocations) || []) do
        after_outcome(changeset, run)
      end
    end)
  end

  defp turn?(steps), do: Enum.any?(steps, &(to_string(&1[:role] || &1["role"]) == "assistant"))

  defp state_attributes(:running, changeset) do
    case Ash.Changeset.get_argument(changeset, :lease_for) do
      nil -> %{}
      ms -> %{lease_expires_at: DateTime.add(DateTime.utc_now(), ms, :millisecond)}
    end
  end

  defp state_attributes(:waiting, changeset) do
    parked? = Ash.Changeset.get_argument(changeset, :parks) > 0

    %{
      blocked_on: Ash.Changeset.get_argument(changeset, :blocked_on) || :tools,
      blocked_reason: if(parked?, do: Ash.Changeset.get_argument(changeset, :blocked_reason)),
      park_kind: if(parked?, do: Ash.Changeset.get_argument(changeset, :park_kind)),
      park_evidence: if(parked?, do: Ash.Changeset.get_argument(changeset, :park_evidence)),
      parked_at: if(parked?, do: DateTime.utc_now()),
      lease_expires_at: nil
    }
  end

  defp state_attributes(:failed, changeset),
    do: %{
      failure_class: Ash.Changeset.get_argument(changeset, :failure_class) || :permanent,
      error_code: Ash.Changeset.get_argument(changeset, :error_code),
      blocked_reason: Ash.Changeset.get_argument(changeset, :blocked_reason),
      lease_expires_at: nil
    }

  defp state_attributes(_queued_or_completed, _changeset),
    do: %{
      blocked_on: nil,
      blocked_reason: nil,
      park_kind: nil,
      park_evidence: nil,
      parked_at: nil,
      lease_expires_at: nil
    }

  @doc false
  # Used by `AshAgent.Run.Changes.Decide` too, for a person's repair turn.
  def append(changeset, context, run, after_seq, steps) do
    steps
    |> Enum.with_index(after_seq + 1)
    |> Enum.reduce_while(:ok, fn {step, seq}, :ok ->
      input =
        step
        |> Map.new(fn {key, value} -> {String.to_existing_atom(to_string(key)), value} end)
        |> Map.take([:role, :parts, :tool_calls, :prompt_fingerprint])
        |> Map.merge(%{run_id: run.id, seq: seq})

      changeset.resource
      |> Info.step()
      |> Ash.Changeset.for_create(
        :append,
        input,
        context
        |> Ash.Context.to_opts(tenant: changeset.tenant)
        |> Keyword.put(:context, %{ash_agent: %{run: run}})
      )
      |> Ash.create()
      |> case do
        {:ok, _step} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp invoke(_changeset, _context, _run, []), do: :ok

  defp invoke(changeset, context, run, calls) do
    identity = Info.execution_identity(changeset.resource)

    case identity.requester_for(run) do
      {:ok, requester} ->
        Enum.reduce_while(calls, :ok, fn call, :ok ->
          case invoke_one(changeset, context, run, requester, call) do
            :ok -> {:cont, :ok}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, reason} ->
        {:error, AshAgent.Invocation.NoPrincipal.exception(reason: reason)}
    end
  end

  defp invoke_one(changeset, context, run, requester, call) do
    call = Map.new(call, fn {key, value} -> {to_string(key), value} end)

    changeset.resource
    |> Info.invocation()
    |> Ash.ActionInput.for_action(
      :invoke,
      %{
        target: call["target"],
        args: call["args"] || %{},
        key: Stepper.invocation_key(run, call["step_seq"], call["tool_call_id"]),
        parent: %{
          run_id: run.id,
          step_seq: call["step_seq"],
          tool_call_id: call["tool_call_id"]
        }
      },
      actor: requester,
      tenant: changeset.tenant,
      authorize?: context.authorize?
    )
    |> Ash.run_action()
    |> case do
      {:ok, row} ->
        if ExecutionIdentity.identity(row.executing_principal) ==
             ExecutionIdentity.identity(run.executing_principal),
           do: :ok,
           else:
             {:error,
              Ash.Error.Changes.InvalidChanges.exception(
                message: "a tool call would run as someone other than its run"
              )}

      {:error, error} ->
        {:error, error}
    end
  end

  defp after_outcome(changeset, %{status: :failed} = run) do
    case AshAgent.Run.Changes.CancelInvocations.cascade(changeset, run) do
      :ok -> {:ok, run}
      {:error, error} -> {:error, error}
    end
  end

  # A run left waiting is woken by what it waits on (`AshAgent.Run.Changes.Wake` when an
  # invocation finishes, `extend` for its budget), or found by the `:step` sweep: a job
  # enqueued now would only end as `:skipped`.
  defp after_outcome(changeset, %{status: :queued} = run), do: Enqueue.step(changeset, run)
  defp after_outcome(_changeset, run), do: {:ok, run}
end

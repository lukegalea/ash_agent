# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Decide do
  @moduledoc """
  The `decide` action's work, after its filter on a run waiting on review.

    * `:accept` completes the run with the answer it holds (`output`, recorded when its
      done-condition sent it to a person).
    * `:repair` appends `note` as a user turn (a repair turn: `repair_count` counts it)
      and queues the run's next step.
    * `:reject` fails the run as `:rejected`, with `"verdict_rejected"`, and cancels its
      tool calls that have not started.

  Deciding is a person-only act (`AshAgent.Mission.Person`): an automation principal, or a
  decision asked for from inside an agent's work, is refused. The decision, its note, who
  made it (`"by"`, the principal) and when are added to the run's `verdict` as
  `"decision"`, beside the verdict the person decided on, and the verdict event
  (`AshAgent.Mission.Verdict`) is emitted with `source: :decision` once the decision is
  committed.

  A host may seal `output` and `verdict` (`AshAgent.Sealed`).
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.{Person, Verdict}
  alias AshAgent.Run.Changes.{CancelInvocations, PersonTurn}
  alias AshAgent.Run.{Enqueue, Info, Journal}
  alias AshAgent.Sealed

  @impl true
  def change(changeset, _opts, context) do
    decision = Ash.Changeset.get_argument(changeset, :decision)
    note = Ash.Changeset.get_argument(changeset, :note)
    identity = Info.execution_identity(changeset.resource)

    decide = &verdict(changeset, &1, decision, note)

    # A sealed verdict is handed to the host's sealing while the changes run, before the
    # person is required below: a decision that is refused there writes nothing.
    sealed =
      if Sealed.sealed?(changeset.resource, :verdict),
        do: sealed_verdict(Person.principal(identity, changeset, context), decide)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Person.require(changeset, identity, context, "decide a run", fn changeset, principal ->
        if Sealed.sealed?(changeset.resource, :verdict),
          do: changeset,
          else: Ash.Changeset.force_change_attribute(changeset, :verdict, decide.(principal))
      end)
    end)
    |> then(&if(sealed, do: Sealed.put(&1, :verdict, sealed, context), else: &1))
    |> decided(decision, note, context)
    |> Ash.Changeset.after_transaction(fn
      _changeset, {:ok, run} ->
        Verdict.emit(run, :decision, sealed || run.verdict)
        {:ok, run}

      _changeset, other ->
        other
    end)
  end

  defp sealed_verdict({:ok, %{type: :person} = principal}, decide), do: decide.(principal)
  defp sealed_verdict(_refused, _decide), do: nil

  # The verdict the person decided on, with their decision in it.
  defp verdict(changeset, principal, decision, note) do
    recorded =
      case Journal.value(changeset.data, :verdict, tenant: changeset.tenant) do
        %{} = verdict when not is_struct(verdict) -> verdict
        _none_or_unreadable -> %{}
      end

    Map.put(recorded, "decision", %{
      "decision" => Atom.to_string(decision),
      "note" => note,
      "by" => AshAgent.Digest.canonical(principal),
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    })
  end

  defp decided(changeset, :accept, _note, _context) do
    changeset
    |> AshStateMachine.transition_state(:completed)
    |> Ash.Changeset.force_change_attributes(%{blocked_on: nil})
  end

  defp decided(changeset, :reject, _note, _context) do
    changeset
    |> AshStateMachine.transition_state(:failed)
    |> Ash.Changeset.force_change_attributes(%{
      blocked_on: nil,
      failure_class: :rejected,
      error_code: "verdict_rejected"
    })
    |> Ash.Changeset.after_action(fn changeset, run ->
      case CancelInvocations.cascade(changeset, run) do
        :ok -> {:ok, run}
        {:error, error} -> {:error, error}
      end
    end)
  end

  defp decided(changeset, :repair, note, context) do
    text = if note in [nil, ""], do: "A reviewer asked you to revise your answer.", else: note

    changeset
    |> PersonTurn.append(text, context)
    |> AshStateMachine.transition_state(:queued)
    |> Ash.Changeset.force_change_attributes(%{
      blocked_on: nil,
      repair_count: changeset.data.repair_count + 1
    })
    |> Sealed.put(:output, nil, context)
    |> Ash.Changeset.after_action(&Enqueue.step/2)
  end
end

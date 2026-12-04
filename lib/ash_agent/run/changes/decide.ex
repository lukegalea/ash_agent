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

  The decision, its note and when it was made are added to the run's `verdict` as
  `"decision"`, beside the verdict the person decided on.
  """

  use Ash.Resource.Change

  require Ash.Expr

  alias AshAgent.Run.Changes.{CancelInvocations, RecordStep}
  alias AshAgent.Run.{Enqueue, Journal}

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data
    decision = Ash.Changeset.get_argument(changeset, :decision)
    note = Ash.Changeset.get_argument(changeset, :note)

    verdict =
      Map.put(data.verdict || %{}, "decision", %{
        "decision" => Atom.to_string(decision),
        "note" => note,
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      })

    changeset
    |> Ash.Changeset.force_change_attribute(:verdict, verdict)
    |> decided(decision, note, context)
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
    data = changeset.data
    text = if note in [nil, ""], do: "A reviewer asked you to revise your answer.", else: note
    step = Journal.user_step(text)

    changeset
    |> Ash.Changeset.filter(Ash.Expr.expr(step_seq == ^data.step_seq))
    |> AshStateMachine.transition_state(:queued)
    |> Ash.Changeset.force_change_attributes(%{
      blocked_on: nil,
      output: nil,
      step_seq: data.step_seq + 1,
      repair_count: data.repair_count + 1
    })
    |> Ash.Changeset.after_action(fn changeset, run ->
      with :ok <- RecordStep.append(changeset, context, run, data.step_seq, [step]) do
        Enqueue.step(changeset, run)
      end
    end)
  end
end

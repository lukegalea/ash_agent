# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Resume do
  @moduledoc """
  The `resume` action's work on a parked run and on a note, after `AshAgent.Run.Changes.Hold`
  (which clears `paused_at` and checks the person).

    * A parked run (`waiting` on one of `AshAgent.Run.park_reasons/0`) is `queued` again, with
      `blocked_on`, `blocked_reason`, `park_kind`, `park_evidence` and `parked_at` cleared, and
      its `deadline_at` moved on by the time it spent parked.
    * `note`, when given, is appended as the run's next user turn, as a reviewer's
      `decide :repair` note is. It is refused on a run that is `running` (a step is under way,
      and its record would land after the note it never saw), on one that waits on its tool
      calls (the note would come between a call and its result), and on one that waits on
      `:review`: the run's answer is a person's to decide, and a reviewer's note goes through
      `decide :repair`, which sends the answer back with it. A note on that run would leave the
      answer it asks to change for a later `decide :accept` to complete.

  A paused run with no note is left as it was: `resume` only clears its pause.

  The act is filtered on the `park_count` it read, as well as on the conditions the action's
  filter holds: a resume read before a later park (a second click, a screen left open) matches
  no row and is refused as a stale record, and neither lifts a park the person never saw nor
  puts the note written for one park into the conversation after the next.
  """

  use Ash.Resource.Change

  require Ash.Expr

  alias AshAgent.Run.Changes.PersonTurn
  alias AshAgent.Sealed

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data

    changeset
    |> Ash.Changeset.filter(Ash.Expr.expr(park_count == ^data.park_count))
    |> unpark(data, context)
    |> note(Ash.Changeset.get_argument(changeset, :note), data, context)
  end

  @doc "Whether `run` waits on one of `AshAgent.Run.park_reasons/0`."
  @spec parked?(map()) :: boolean()
  def parked?(%{status: :waiting, blocked_on: blocked_on}),
    do: blocked_on in AshAgent.Run.park_reasons()

  def parked?(_run), do: false

  defp unpark(changeset, data, context) do
    if parked?(data) do
      now = DateTime.utc_now()

      changeset
      |> AshStateMachine.transition_state(:queued)
      |> Ash.Changeset.force_change_attributes(%{
        blocked_on: nil,
        park_kind: nil,
        parked_at: nil,
        deadline_at: deadline(data.deadline_at, data.parked_at, now)
      })
      |> Sealed.put_all(%{blocked_reason: nil, park_evidence: nil}, context)
    else
      changeset
    end
  end

  # The time it spent parked is not the run's: its deadline moves on by it.
  defp deadline(%DateTime{} = deadline, %DateTime{} = parked_at, now) do
    parked = max(DateTime.diff(now, parked_at, :microsecond), 0)
    DateTime.add(deadline, parked, :microsecond)
  end

  defp deadline(deadline, _parked_at, _now), do: deadline

  defp note(changeset, nil, _data, _context), do: changeset

  defp note(changeset, _note, %{status: :running}, _context) do
    Ash.Changeset.add_error(changeset,
      field: :note,
      message: "a step of the run is under way; resume it without a note, or once it is recorded"
    )
  end

  defp note(changeset, _note, %{status: :waiting, blocked_on: blocked_on}, _context)
       when blocked_on in [:tools, :human] do
    Ash.Changeset.add_error(changeset,
      field: :note,
      message: "the run waits on its tool calls; a note would come between a call and its result"
    )
  end

  defp note(changeset, _note, %{status: :waiting, blocked_on: :review}, _context) do
    Ash.Changeset.add_error(changeset,
      field: :note,
      message:
        "the run's answer waits on review; send it back with the note through decide :repair"
    )
  end

  defp note(changeset, note, %{status: status}, context) when status in [:queued, :waiting],
    do: PersonTurn.append(changeset, note, context)

  # A finished run: `Hold` has said so.
  defp note(changeset, _note, _data, _context), do: changeset
end

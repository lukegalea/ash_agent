# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Resume do
  @moduledoc """
  The `resume` action's work on a parked run and on a note, after `AshAgent.Run.Changes.Hold`
  (which clears `paused_at` and checks the person).

    * A parked run (`waiting` on one of `AshAgent.Run.park_reasons/0`) is `queued` again, with
      `blocked_on`, `blocked_reason` and `parked_at` cleared, and its `deadline_at` moved on by
      the time it spent parked.
    * `note`, when given, is appended as the run's next user turn, as a reviewer's
      `decide :repair` note is. It is refused on a run that is `running` (a step is under way,
      and its record would land after the note it never saw) and on one that waits on its tool
      calls (the note would come between a call and its result).

  A paused run with no note is left as it was: `resume` only clears its pause.
  """

  use Ash.Resource.Change

  alias AshAgent.Run.Changes.PersonTurn

  @impl true
  def change(changeset, _opts, context) do
    data = changeset.data

    changeset
    |> unpark(data)
    |> note(Ash.Changeset.get_argument(changeset, :note), data, context)
  end

  @doc "Whether `run` waits on one of `AshAgent.Run.park_reasons/0`."
  @spec parked?(map()) :: boolean()
  def parked?(%{status: :waiting, blocked_on: blocked_on}),
    do: blocked_on in AshAgent.Run.park_reasons()

  def parked?(_run), do: false

  defp unpark(changeset, data) do
    if parked?(data) do
      now = DateTime.utc_now()

      changeset
      |> AshStateMachine.transition_state(:queued)
      |> Ash.Changeset.force_change_attributes(%{
        blocked_on: nil,
        blocked_reason: nil,
        parked_at: nil,
        deadline_at: deadline(data.deadline_at, data.parked_at, now)
      })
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

  defp note(changeset, note, %{status: status}, context) when status in [:queued, :waiting],
    do: PersonTurn.append(changeset, note, context)

  # A finished run: `Hold` has said so.
  defp note(changeset, _note, _data, _context), do: changeset
end

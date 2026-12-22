# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.PersonTurn do
  @moduledoc false
  # A person's words as the run's next user turn: a reviewer's `decide :repair` note, and the
  # note `resume` carries. The update is filtered on the `step_seq` it read, so a turn written
  # from a stale reading matches no row and is refused; the step is appended in the same
  # transaction, after the run's row.

  require Ash.Expr

  alias AshAgent.Run.Changes.RecordStep
  alias AshAgent.Run.Journal

  @doc false
  @spec append(Ash.Changeset.t(), String.t(), map()) :: Ash.Changeset.t()
  def append(changeset, text, context) do
    seq = changeset.data.step_seq

    changeset
    |> Ash.Changeset.filter(Ash.Expr.expr(step_seq == ^seq))
    |> Ash.Changeset.force_change_attribute(:step_seq, seq + 1)
    |> Ash.Changeset.after_action(fn changeset, run ->
      with :ok <- RecordStep.append(changeset, context, run, seq, [Journal.user_step(text)]) do
        {:ok, run}
      end
    end)
  end
end

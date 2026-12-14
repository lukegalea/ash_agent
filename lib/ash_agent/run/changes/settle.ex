# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Settle do
  @moduledoc """
  The `settle` action's work, after its `optimistic_lock(:budget_lock)`
  (`AshAgent.Run.Budget`).

  Releases the hold of the lease `epoch` of the run `run_id`, when it still has one, and
  adds what the call used to `prompt_tokens_used`, `output_tokens_used` and, both together,
  `budget_spent`. A call is settled whatever became of its lease or its run: a hold already
  released by a later lease releases nothing, and what the call used is still recorded.
  """

  use Ash.Resource.Change

  alias AshAgent.Run.Budget

  @impl true
  def change(changeset, _opts, _context) do
    data = changeset.data

    key =
      Budget.hold_key(
        Ash.Changeset.get_argument(changeset, :run_id),
        Ash.Changeset.get_argument(changeset, :epoch)
      )

    {held, holds} = Map.pop(data.budget_holds, key, 0)
    prompt = Ash.Changeset.get_argument(changeset, :prompt_tokens)
    output = Ash.Changeset.get_argument(changeset, :output_tokens)

    Ash.Changeset.force_change_attributes(changeset, %{
      budget_holds: holds,
      budget_reserved: data.budget_reserved - held,
      budget_spent: data.budget_spent + prompt + output,
      prompt_tokens_used: data.prompt_tokens_used + prompt,
      output_tokens_used: data.output_tokens_used + output
    })
  end
end

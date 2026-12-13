# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Changes.Account do
  @moduledoc """
  The work of `hold_grant` and `settle_grant`, after their `optimistic_lock(:budget_lock)`
  (`AshAgent.Delegation.Grant`): both write a child's share on the run that delegated.

  `:hold` adds the grant to what is held. It is also filtered on the run still waiting for its
  tool calls, at the step it was read at, and on the tokens spent and held staying within
  `budget_limit`: a run that ended, or moved on, holds nothing for anyone. Holding twice for one child is
  refused.

  `:settle` releases the hold and adds what the child used. A child with no hold is refused,
  so nothing is charged twice. A run that has itself finished is still settled: its record of
  what its children used stays right.
  """

  use Ash.Resource.Change

  require Ash.Expr

  alias AshAgent.Delegation.Grant
  alias AshAgent.Run.Budget

  @impl true
  def init(opts) do
    if opts[:act] in [:hold, :settle],
      do: {:ok, opts},
      else: {:error, "act must be :hold or :settle"}
  end

  @impl true
  def change(changeset, opts, _context) do
    run = changeset.data
    child_id = Ash.Changeset.get_argument(changeset, :child_id)
    held? = is_map_key((run.delegated || %{})["held"] || %{}, child_id)

    case {opts[:act], held?} do
      {:hold, false} -> hold(changeset, run, child_id)
      {:settle, true} -> settle(changeset, run, child_id)
      {:hold, true} -> error(changeset, "already holds a grant for that run")
      {:settle, false} -> error(changeset, "holds no grant for that run")
    end
  end

  defp error(changeset, message),
    do: Ash.Changeset.add_error(changeset, field: :delegated, message: message)

  defp hold(changeset, run, child_id) do
    grant = Ash.Changeset.get_argument(changeset, :grant)

    # A run that waits for its calls has no model call open, so what its own leases still hold
    # was left by a worker that died, as `AshAgent.Run.Budget.reserve/2` has it.
    holds =
      run.budget_holds
      |> Budget.release_earlier(run.id, run.lease_epoch + 1)
      |> Map.put(key(child_id), grant["tokens"])

    reserved = holds |> Map.values() |> Enum.sum()

    changeset
    |> Ash.Changeset.filter(
      Ash.Expr.expr(
        status == :waiting and blocked_on == :tools and step_seq == ^run.step_seq and
          (is_nil(budget_limit) or budget_spent + ^reserved <= budget_limit)
      )
    )
    |> Ash.Changeset.force_change_attributes(%{
      budget_holds: holds,
      budget_reserved: reserved,
      delegated: Grant.hold(run, child_id, grant)
    })
  end

  defp settle(changeset, run, child_id) do
    used = Ash.Changeset.get_argument(changeset, :used)
    holds = Map.delete(run.budget_holds, key(child_id))

    Ash.Changeset.force_change_attributes(changeset, %{
      budget_holds: holds,
      budget_reserved: holds |> Map.values() |> Enum.sum(),
      budget_spent: run.budget_spent + (used["tokens"] || 0),
      delegated: Grant.settle(run, child_id, used)
    })
  end

  # A hold is keyed by the run and the lease that took it (`AshAgent.Run.Budget`). A grant is
  # held for a child before its first lease.
  defp key(child_id), do: Budget.hold_key(child_id, 0)
end

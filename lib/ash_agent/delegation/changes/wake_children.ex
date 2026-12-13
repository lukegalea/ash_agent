# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Changes.WakeChildren do
  @moduledoc """
  Enqueues the next step of every unfinished run below the one resumed: they were held while
  it was paused. The `:step` sweep finds a run whose job was lost, and a child that is paused
  itself has no step to take. On a resource that does not delegate it does nothing.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.Delegation.Child
  alias AshAgent.Run.Enqueue

  @impl true
  def change(changeset, _opts, _context) do
    if Child.adopted?(changeset.resource),
      do: Ash.Changeset.after_action(changeset, &wake/2),
      else: changeset
  end

  defp wake(changeset, run) do
    changeset.resource
    |> Ash.Query.filter(
      (parent_run_id == ^run.id or root_run_id == ^run.id) and status in [:queued, :waiting]
    )
    |> Ash.Query.select([:id])
    |> Ash.read(tenant: changeset.tenant, authorize?: false)
    |> case do
      {:ok, children} ->
        Enum.each(children, &Enqueue.wake(changeset.resource, &1.id, changeset.tenant))
        {:ok, run}

      {:error, error} ->
        {:error, error}
    end
  end
end

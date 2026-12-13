# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Gated do
  @moduledoc "Passes `AshAgent.Test.Delegating.Gate` once a run is created and once a grant is settled."

  use Ash.Resource.Change

  alias AshAgent.Test.Delegating.Gate

  @impl true
  def change(changeset, _opts, _context) do
    case changeset.action.name do
      :start -> Ash.Changeset.after_action(changeset, &pass(&1, &2, :starting))
      :settle_grant -> Ash.Changeset.after_action(changeset, &pass(&1, &2, :settling))
      _other -> changeset
    end
  end

  defp pass(_changeset, run, point) do
    Gate.pass(point)
    {:ok, run}
  end
end

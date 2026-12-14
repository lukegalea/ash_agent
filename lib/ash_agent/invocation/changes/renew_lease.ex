# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Changes.RenewLease do
  @moduledoc """
  The `renew_lease` action's work, after its filter on the claimed epoch: the lease runs for
  `lease_for` milliseconds from now. Nothing else of the row changes.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    lease_for = Ash.Changeset.get_argument(changeset, :lease_for)

    Ash.Changeset.force_change_attribute(
      changeset,
      :lease_expires_at,
      DateTime.add(DateTime.utc_now(), lease_for, :millisecond)
    )
  end
end

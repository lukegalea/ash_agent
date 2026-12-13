# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Traced do
  @moduledoc """
  Sets a new run's `traceparent` as a host does, from its current span, and a correlation id of
  its own.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.force_change_attribute(:traceparent, Process.get(:test_traceparent))
    |> Ash.Changeset.force_change_attribute(:correlation_id, Ash.UUID.generate())
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.NameErrors do
  @moduledoc """
  Names an error of the action by its type on a host that encrypts content
  (`AshAgent.Sealed.reported/2`).
  """

  use Ash.Resource.Change

  alias AshAgent.Sealed

  @impl true
  def change(%{resource: resource} = changeset, _opts, _context) do
    if Sealed.encrypts?(resource) do
      Ash.Changeset.around_transaction(changeset, fn changeset, callback ->
        Sealed.reported(resource, fn -> callback.(changeset) end)
      end)
    else
      changeset
    end
  end
end

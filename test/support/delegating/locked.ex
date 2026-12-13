# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Locked do
  @moduledoc """
  `optimistic_lock(:revision)` on every update, as a host that locks every write to a row has it,
  unless `config :ash_agent, :only_own_locks, true`: then the package's own locks stand alone.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, context) do
    if Application.get_env(:ash_agent, :only_own_locks) do
      changeset
    else
      {module, opts} = Ash.Resource.Change.Builtins.optimistic_lock(:revision)
      module.change(changeset, opts, context)
    end
  end
end

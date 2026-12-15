# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Validations.WriteScope do
  @moduledoc """
  Refuses a mission whose write scope holds a term nothing enforces
  (`AshAgent.Mission.Scope.problem/2`), when it is defined and again when it is approved.
  """

  use Ash.Resource.Validation

  alias AshAgent.Mission.{Info, Scope}

  @impl true
  def validate(changeset, _opts, _context) do
    scope = Ash.Changeset.get_attribute(changeset, :write_scope) || %{}

    case Scope.problem(scope, Info.path_enforcer(changeset.resource)) do
      nil -> :ok
      problem -> {:error, field: :write_scope, message: problem}
    end
  end
end

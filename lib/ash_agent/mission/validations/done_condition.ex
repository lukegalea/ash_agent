# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Validations.DoneCondition do
  @moduledoc """
  Refuses a mission whose `done_condition` is not one of the done-conditions the host lists
  (`AshAgent.Mission.NamedCondition`), or is one that does not implement
  `AshAgent.Mission.DoneCondition`, when it is defined and again when it is approved.
  """

  use Ash.Resource.Validation

  alias AshAgent.Mission.NamedCondition

  @impl true
  def validate(changeset, _opts, _context) do
    with name when not is_nil(name) <- Ash.Changeset.get_attribute(changeset, :done_condition),
         {:error, message} <- NamedCondition.resolve(changeset.resource, name) do
      {:error, field: :done_condition, message: message}
    else
      _none_or_listed -> :ok
    end
  end
end

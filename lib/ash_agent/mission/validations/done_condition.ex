# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Validations.DoneCondition do
  @moduledoc """
  Refuses a mission whose `done_condition` is not a module implementing
  `AshAgent.Mission.DoneCondition`, when it is defined and again when it is approved.
  """

  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :done_condition) do
      nil ->
        :ok

      module when is_atom(module) ->
        if Code.ensure_loaded?(module) and function_exported?(module, :check, 4) do
          :ok
        else
          {:error,
           field: :done_condition,
           message: "#{inspect(module)} does not implement AshAgent.Mission.DoneCondition"}
        end

      other ->
        {:error,
         field: :done_condition,
         message: "done_condition must be a module, got: #{inspect(other)}"}
    end
  end
end

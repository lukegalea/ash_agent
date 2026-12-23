# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Validations.AdmittedAgents do
  @moduledoc """
  Refuses a mission whose `admitted_agents` is not a list a person could approve
  (`AshAgent.Mission.Admission.problem/1`), when it is defined and again when it is approved.
  """

  use Ash.Resource.Validation

  alias AshAgent.Mission.Admission

  @impl true
  def validate(changeset, _opts, _context) do
    case Admission.problem(Ash.Changeset.get_attribute(changeset, :admitted_agents)) do
      nil -> :ok
      problem -> {:error, field: :admitted_agents, message: problem}
    end
  end
end

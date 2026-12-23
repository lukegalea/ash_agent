# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Changes.AdmittedAgents do
  @moduledoc """
  Keeps a defined mission's `admitted_agents` in one form (`AshAgent.Mission.Admission.normalize/1`),
  so the digest an approval binds does not depend on how the list was written.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Admission

  @impl true
  def change(changeset, _opts, _context) do
    admitted = Ash.Changeset.get_attribute(changeset, :admitted_agents)

    if is_list(admitted) and is_nil(Admission.problem(admitted)),
      do:
        Ash.Changeset.force_change_attribute(
          changeset,
          :admitted_agents,
          Admission.normalize(admitted)
        ),
      else: changeset
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.NotAPerson do
  @moduledoc """
  A mission's approval was refused because the actor is not a person acting as themselves:
  the host named it an automation principal (`c:AshAgent.ExecutionIdentity.principal_for/2`).
  Approving a mission is a human-only act.
  """

  use Splode.Error, fields: [:principal], class: :forbidden

  @impl true
  def message(_error), do: "only a person acting as themselves may approve a mission"
end

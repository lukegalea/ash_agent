# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.NotAPerson do
  @moduledoc """
  A person-only act of mission work was refused because the actor is not a person acting as
  themselves: the host named it an automation principal
  (`c:AshAgent.ExecutionIdentity.principal_for/2`), or the act was asked for from inside an
  agent's work. See `AshAgent.Mission.Person`.
  """

  use Splode.Error, fields: [:principal, act: "approve a mission"], class: :forbidden

  @impl true
  def message(error), do: "only a person acting as themselves may #{error.act}"
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Pins do
  @moduledoc """
  The test host's `AshAgent.Mission.Pins`: answers what a test set with `set/1`, nothing by
  default. `restore/0` clears it.
  """

  @behaviour AshAgent.Mission.Pins

  @impl true
  def current(_mission), do: Application.get_env(:ash_agent, :test_pins, %{})

  def set(pins), do: Application.put_env(:ash_agent, :test_pins, pins)
  def restore, do: Application.delete_env(:ash_agent, :test_pins)
end

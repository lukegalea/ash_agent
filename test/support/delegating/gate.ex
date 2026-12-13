# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Gate do
  @moduledoc """
  Stops a worker at a named point of its transaction, for the tests of what else may happen
  there: `:starting` once a run's row is written, `:settling` once a grant is settled.

    * `kill(point)`: the next worker to reach it exits, before its transaction commits;
    * `hold(point)`: the next worker to reach it sends the caller `{:held, pid}` and waits for
      `:go`.
  """

  def kill(point), do: Application.put_env(:ash_agent, __MODULE__, {point, :kill})
  def hold(point), do: Application.put_env(:ash_agent, __MODULE__, {point, self()})
  def open, do: Application.delete_env(:ash_agent, __MODULE__)

  @doc "Called by the test host's changes at `point`."
  def pass(point) do
    case Application.get_env(:ash_agent, __MODULE__) do
      {^point, act} ->
        open()
        stop(act)

      _elsewhere ->
        :ok
    end
  end

  defp stop(:kill), do: exit(:worker_killed)

  defp stop(test) do
    send(test, {:held, self()})

    receive do
      :go -> :ok
    after
      10_000 -> exit(:never_released)
    end
  end
end

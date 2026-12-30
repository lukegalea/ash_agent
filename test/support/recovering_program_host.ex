# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.RecoveringProgramHost do
  @moduledoc """
  The test program host, able to answer a restarted step from `host_context[:recover]`.
  `:run` (no `:recover` in the context) says the step may run again.
  """
  @behaviour AshAgent.Program.Host

  @impl true
  def call_tool(tool, args, call), do: AshAgent.Test.ProgramHost.call_tool(tool, args, call)

  @impl true
  def decide(table, inputs, call), do: AshAgent.Test.ProgramHost.decide(table, inputs, call)

  @impl true
  def ask(prompt, value, call), do: AshAgent.Test.ProgramHost.ask(prompt, value, call)

  @impl true
  def program(ref, host_context), do: AshAgent.Test.ProgramHost.program(ref, host_context)

  @impl true
  def gate(verdict, host_context), do: AshAgent.Test.ProgramHost.gate(verdict, host_context)

  @impl true
  def recover(%{host_context: agent}) do
    case Agent.get(agent, &Map.get(&1, :recover)) do
      nil -> :run
      fun -> fun.()
    end
  end
end

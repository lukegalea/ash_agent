# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ProgramHost do
  @moduledoc "A program host over a few visits, which records the calls it gets."
  @behaviour AshAgent.Program.Host

  # host_context: an Agent holding %{calls: [...], fail: MapSet of paths to fail once}

  @visits %{
    "v1" => %{"id" => "v1", "clinic" => "north", "notes" => String.duplicate("a", 1200)},
    "v2" => %{"id" => "v2", "clinic" => "north", "notes" => "short"},
    "v3" => %{"id" => "v3", "clinic" => "south", "notes" => String.duplicate("b", 3000)}
  }

  @impl true
  def call_tool(tool, args, call) do
    record(call, {:tool, tool, args})
    if ms = Agent.get(call.host_context, &Map.get(&1, :sleep_ms)), do: Process.sleep(ms)

    if fail?(call),
      do: {:error, "unavailable"},
      else: tool(tool, args)
  end

  defp tool("list_visits", %{"clinic" => clinic}) do
    ids =
      @visits
      |> Map.values()
      |> Enum.filter(&(&1["clinic"] == clinic))
      |> Enum.map(& &1["id"])
      |> Enum.sort()

    {:ok, %{"ids" => ids, "count" => length(ids)}}
  end

  defp tool("list_visits", _),
    do: {:ok, %{"ids" => @visits |> Map.keys() |> Enum.sort(), "count" => 3}}

  defp tool("read_visit", %{"id" => id}), do: {:ok, Map.fetch!(@visits, id)}
  defp tool("close_visit", %{"id" => id}), do: {:ok, %{"closed" => id}}
  defp tool(other, _), do: {:error, "no tool #{other}"}

  @impl true
  def decide("triage", %{"length" => length}, call) do
    record(call, {:decide, length})
    {:ok, if(length > 2000, do: "review", else: "file")}
  end

  @impl true
  def ask(prompt, value, call) do
    record(call, {:ask, prompt})
    {:ok, "summary of #{length(List.wrap(value))} items"}
  end

  @impl true
  def program(ref, agent) do
    document = Agent.get(agent, &Map.get(Map.get(&1, :programs, %{}), ref))
    if after_read = Agent.get(agent, &Map.get(&1, :after_read)), do: after_read.(ref)
    if document, do: {:ok, document}, else: {:error, :unknown}
  end

  @impl true
  def gate(_verdict, nil), do: :allow

  def gate(verdict, agent) do
    case Agent.get(agent, &Map.get(&1, :gate)) do
      nil -> :allow
      fun -> fun.(verdict)
    end
  end

  defp record(%{host_context: agent, path: path}, call),
    do:
      Agent.update(agent, fn state ->
        Map.update(state, :calls, [{path, call}], &[{path, call} | &1])
      end)

  defp fail?(%{host_context: agent, path: path}) do
    Agent.get_and_update(agent, fn state ->
      fail = Map.get(state, :fail, MapSet.new())

      if MapSet.member?(fail, path),
        do: {true, %{state | fail: MapSet.delete(fail, path)}},
        else: {false, state}
    end)
  end
end

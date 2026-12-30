# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.RecoveryTest.LostWrite do
  @moduledoc false
  @behaviour AshAgent.Program.Journal

  # state: %{store: a Journal.Memory agent, drop: an agent holding the paths whose first
  # recorded result is dropped once}
  def fetch(s, key), do: AshAgent.Program.Journal.Memory.fetch(s.store, key)
  def claim(s, key), do: AshAgent.Program.Journal.Memory.claim(s.store, key)
  def release(s, key), do: AshAgent.Program.Journal.Memory.release(s.store, key)

  def put(s, key, result) do
    drop? =
      Agent.get_and_update(s.drop, fn set ->
        {MapSet.member?(set, elem(key, 2)), MapSet.delete(set, elem(key, 2))}
      end)

    if drop?, do: :ok, else: AshAgent.Program.Journal.Memory.put(s.store, key, result)
  end
end

defmodule AshAgent.Program.RecoveryTest do
  use ExUnit.Case, async: true

  alias AshAgent.Program
  alias AshAgent.Program.Journal
  alias AshAgent.Test.ProgramHost, as: Host
  alias AshAgent.Test.RecoveringProgramHost, as: Recovering

  @tools ["list_visits", "read_visit", "close_visit"]

  @closing %{
    "steps" => [
      %{"id" => "close", "kind" => "tool", "tool" => "close_visit", "args" => %{"id" => "\"v1\""}}
    ]
  }

  @closings %{
    "steps" => [
      %{
        "id" => "notes",
        "kind" => "map",
        "over" => "[\"v1\", \"v2\", \"v3\"]",
        "as" => "visit_id",
        "max" => 50,
        "steps" => [
          %{
            "id" => "close",
            "kind" => "tool",
            "tool" => "close_visit",
            "args" => %{"id" => "visit_id"}
          }
        ]
      },
      %{"kind" => "return", "value" => "for n in notes return n.closed"}
    ]
  }

  setup do
    {:ok, agent} = Agent.start_link(fn -> %{calls: [], fail: MapSet.new()} end)
    {:ok, agent: agent}
  end

  defp lost(paths) do
    {:ok, store} = Journal.Memory.start_link()
    {:ok, drop} = Agent.start_link(fn -> MapSet.new(paths) end)
    {AshAgent.Program.RecoveryTest.LostWrite, %{store: store, drop: drop}}
  end

  defp run(document, agent, options) do
    Program.run(
      document,
      %{},
      options ++
        [
          host: agent.host,
          host_context: agent.agent,
          tools: @tools,
          effects: %{"list_visits" => :read, "read_visit" => :read},
          max_tool_calls: 100,
          max_asks: 5,
          max_decisions: 5,
          max_programs: 5,
          invocation_id: "call-1",
          max_concurrency: 4
        ]
    )
  end

  defp both(agent, host) do
    %{host: host, agent: agent}
  end

  defp tool(id, tool, args),
    do: %{"id" => id, "kind" => "tool", "tool" => tool, "args" => args}

  defp calls(agent), do: agent |> Agent.get(& &1.calls) |> Enum.reverse()

  defp paths(agent), do: agent |> calls() |> Enum.map(&elem(&1, 0))

  defp count_calls(agent, path), do: paths(agent) |> Enum.count(&(&1 == path))

  defp with_agent(%{agent: agent}, updates), do: Agent.update(agent, &Map.merge(&1, updates))

  defp outcome_unknown_events do
    ref = make_ref()
    test = self()

    :ok =
      :telemetry.attach(
        "outcome-unknown-#{inspect(ref)}",
        [:ash_agent, :program, :outcome_unknown],
        fn _event, _measurements, metadata, _config ->
          send(test, {:outcome_unknown, metadata})
        end,
        nil
      )

    :ok
  end

  describe "a claim with no result" do
    test "a write that was made but not recorded is not made again", %{agent: agent} do
      journal = lost(["close"])
      outcome_unknown_events()

      assert {:ok, _} = run(@closing, both(agent, Host), journal: journal)
      assert count_calls(agent, "close") == 1

      assert {:error, {:failed, errors}} = run(@closing, both(agent, Host), journal: journal)
      assert inspect(errors) =~ "left no recorded result"

      assert count_calls(agent, "close") == 1

      assert_received {:outcome_unknown, %{path: "close"}}
    end

    test "is answered when the host answers from its own record", %{agent: agent} do
      journal = lost(["close"])
      with_agent(both(agent, Recovering), %{recover: fn -> {:ok, %{"closed" => "v1"}} end})

      assert {:ok, _} = run(@closing, both(agent, Recovering), journal: journal)
      assert count_calls(agent, "close") == 1

      assert {:ok, %{value: %{"closed" => "v1"}}} =
               run(@closing, both(agent, Recovering), journal: journal)

      assert count_calls(agent, "close") == 1
    end

    test "is run again when the host vouches that it may", %{agent: agent} do
      journal = lost(["close"])

      assert {:ok, _} = run(@closing, both(agent, Recovering), journal: journal)
      assert count_calls(agent, "close") == 1

      assert {:ok, _} = run(@closing, both(agent, Recovering), journal: journal)
      assert count_calls(agent, "close") == 2
    end

    test "stays held when the host answers that it cannot yet", %{agent: agent} do
      journal = lost(["close"])
      with_agent(both(agent, Recovering), %{recover: fn -> {:error, "reconciling"} end})

      assert {:ok, _} = run(@closing, both(agent, Recovering), journal: journal)
      assert count_calls(agent, "close") == 1

      assert {:error, {:failed, errors}} =
               run(@closing, both(agent, Recovering), journal: journal)

      assert inspect(errors) =~ "reconciling"
      assert count_calls(agent, "close") == 1
    end
  end

  test "a call that returned an error is made again", %{agent: agent} do
    {:ok, journal} = Journal.Memory.start_link()
    Agent.update(agent, &Map.put(&1, :fail, MapSet.new(["close"])))

    assert {:error, {:failed, _}} =
             run(@closing, both(agent, Host), journal: {Journal.Memory, journal})

    assert count_calls(agent, "close") == 1

    assert {:ok, _} = run(@closing, both(agent, Host), journal: {Journal.Memory, journal})
    assert count_calls(agent, "close") == 2
  end

  test "reads are never claimed", %{agent: agent} do
    journal = lost(["visits"])
    document = %{"steps" => [tool("visits", "list_visits", %{"clinic" => "\"north\""})]}

    assert {:ok, _} = run(document, both(agent, Host), journal: journal)
    assert count_calls(agent, "visits") == 1

    assert {:ok, _} = run(document, both(agent, Host), journal: journal)
    assert count_calls(agent, "visits") == 2
  end

  test "in a map, a sibling that started is held, the others are reused or retried", %{
    agent: agent
  } do
    journal = lost(["notes[0].close"])

    with_agent(both(agent, Recovering), %{
      fail: MapSet.new(["notes[2].close"]),
      recover: fn -> {:error, "pending"} end
    })

    assert {:error, {:failed, _}} = run(@closings, both(agent, Recovering), journal: journal)
    assert Enum.sort(paths(agent)) == ["notes[0].close", "notes[1].close", "notes[2].close"]

    assert {:error, {:failed, _}} = run(@closings, both(agent, Recovering), journal: journal)

    # Run 2 made only the call the failure had released: the started sibling stays held and
    # the finished one is replayed (concurrency makes the recorded order vary).
    assert length(paths(agent)) == 4
    assert Enum.count(paths(agent), &(&1 == "notes[1].close")) == 1
    assert Enum.count(paths(agent), &(&1 == "notes[2].close")) == 2

    with_agent(both(agent, Recovering), %{recover: fn -> {:ok, %{"closed" => "v1"}} end})
    assert {:ok, %{value: value}} = run(@closings, both(agent, Recovering), journal: journal)
    assert value == ["v1", "v2", "v3"]
    assert length(paths(agent)) == 4
  end

  test "two drivers of one invocation never repeat an effect", %{agent: agent} do
    {:ok, journal} = Journal.Memory.start_link()
    with_agent(both(agent, Host), %{sleep_ms: 20})

    options = [
      host: Host,
      host_context: agent,
      tools: @tools,
      effects: %{"list_visits" => :read, "read_visit" => :read},
      max_tool_calls: 100,
      max_asks: 5,
      max_decisions: 5,
      max_programs: 5,
      invocation_id: "call-1",
      journal: {Journal.Memory, journal}
    ]

    tasks = for _ <- 1..2, do: Task.async(fn -> Program.run(@closing, %{}, options) end)
    [first, second] = for task <- tasks, do: Task.await(task, 30_000)

    results = [first, second]
    assert Enum.any?(results, &match?({:ok, _}, &1))

    freq = paths(agent) |> Enum.frequencies()
    assert Map.get(freq, "close") == 1
  end
end

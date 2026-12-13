# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ProgramTest.Host do
  @moduledoc false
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
  def run_program("count_north", _inputs, call) do
    record(call, {:program, "count_north"})
    {:ok, 2}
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

defmodule AshAgent.ProgramTest do
  use ExUnit.Case, async: true

  alias AshAgent.Program
  alias AshAgent.Program.Journal
  alias AshAgent.ProgramTest.Host

  @long_notes %{
    "inputs" => %{"clinic" => %{"type" => "string"}},
    "steps" => [
      %{
        "id" => "visits",
        "kind" => "tool",
        "tool" => "list_visits",
        "args" => %{"clinic" => "clinic"}
      },
      %{
        "id" => "notes",
        "kind" => "map",
        "over" => "visits.ids",
        "as" => "visit_id",
        "max" => 50,
        "steps" => [
          %{
            "id" => "visit",
            "kind" => "tool",
            "tool" => "read_visit",
            "args" => %{"id" => "visit_id"}
          },
          %{
            "id" => "entry",
            "kind" => "reduce",
            "expr" => "{id: visit.id, length: string length(visit.notes), clinic: clinic}"
          }
        ]
      },
      %{"id" => "long", "kind" => "filter", "over" => "notes", "where" => "item.length > 1000"},
      %{"kind" => "return", "value" => "{ids: for n in long return n.id, total: visits.count}"}
    ]
  }

  setup do
    {:ok, agent} = Agent.start_link(fn -> %{calls: [], fail: MapSet.new()} end)
    {:ok, agent: agent}
  end

  defp run(document, inputs, agent, options \\ []) do
    Program.run(document, inputs, [host: Host, host_context: agent] ++ options)
  end

  defp calls(agent), do: agent |> Agent.get(& &1.calls) |> Enum.reverse()

  test "a map over a tool's list, a filter and a return run without a model", %{agent: agent} do
    assert {:ok, result} = run(@long_notes, %{"clinic" => "north"}, agent)
    assert result.value == %{"ids" => ["v1"], "total" => 2}
    assert result.verdict.tools == ["list_visits", "read_visit"]

    paths = agent |> calls() |> Enum.map(&elem(&1, 0))
    assert "visits" in paths
    assert "notes[0].visit" in paths
    assert "notes[1].visit" in paths
  end

  test "every input name and outer result reaches a map's body (closure over clinic)", %{
    agent: agent
  } do
    document =
      put_in(@long_notes, ["steps", Access.at(3), "value"], "for n in notes return n.clinic")

    assert {:ok, %{value: ["south"]}} = run(document, %{"clinic" => "south"}, agent)
  end

  test "a switch runs the first case that holds, then the default, else null", %{agent: agent} do
    document = fn count ->
      %{
        "steps" => [
          %{"id" => "n", "kind" => "reduce", "expr" => "#{count}"},
          %{
            "id" => "route",
            "kind" => "switch",
            "cases" => [
              %{
                "when" => "n > 2",
                "steps" => [%{"id" => "many", "kind" => "reduce", "expr" => "\"many\""}]
              },
              %{
                "when" => "n = 1",
                "steps" => [
                  %{"id" => "one", "kind" => "reduce", "expr" => "\"one: \" + string(n)"}
                ]
              }
            ]
          }
        ]
      }
    end

    assert {:ok, %{value: "many"}} = run(document.(5), %{}, agent)
    assert {:ok, %{value: "one: 1"}} = run(document.(1), %{}, agent)
    assert {:ok, %{value: nil}} = run(document.(0), %{}, agent)

    with_default =
      put_in(document.(0), ["steps", Access.at(1), "default"], %{
        "steps" => [%{"id" => "none", "kind" => "reduce", "expr" => "\"none\""}]
      })

    assert {:ok, %{value: "none"}} = run(with_default, %{}, agent)
  end

  test "a switch body can call tools and see the map element around it", %{agent: agent} do
    document = %{
      "steps" => [
        %{"id" => "visits", "kind" => "tool", "tool" => "list_visits"},
        %{
          "id" => "triaged",
          "kind" => "map",
          "over" => "visits.ids",
          "max" => 10,
          "concurrency" => 2,
          "steps" => [
            %{
              "id" => "route",
              "kind" => "switch",
              "cases" => [
                %{
                  "when" => "item = \"v3\"",
                  "steps" => [
                    %{
                      "id" => "closed",
                      "kind" => "tool",
                      "tool" => "close_visit",
                      "args" => %{"id" => "item"}
                    }
                  ]
                }
              ],
              "default" => %{
                "steps" => [%{"id" => "kept", "kind" => "reduce", "expr" => "{kept: item}"}]
              }
            }
          ]
        }
      ]
    }

    assert {:ok, %{value: value}} = run(document, %{}, agent)
    assert value == [%{"kept" => "v1"}, %{"kept" => "v2"}, %{"closed" => "v3"}]
    assert Enum.any?(calls(agent), fn {path, _} -> path == "triaged[2].route.cases[0].closed" end)
  end

  test "decide, ask and program steps go through the host", %{agent: agent} do
    document = %{
      "steps" => [
        %{
          "id" => "visit",
          "kind" => "tool",
          "tool" => "read_visit",
          "args" => %{"id" => "\"v3\""}
        },
        %{
          "id" => "route",
          "kind" => "decide",
          "table" => "triage",
          "inputs" => %{"length" => "string length(visit.notes)"}
        },
        %{"id" => "summary", "kind" => "ask", "prompt" => "Summarise", "value" => "[visit.id]"},
        %{"id" => "north", "kind" => "program", "ref" => "count_north"},
        %{"kind" => "return", "value" => "[route, summary, north]"}
      ]
    }

    assert {:ok, %{value: ["review", "summary of 1 items", 2]}} = run(document, %{}, agent)
  end

  describe "the journal" do
    test "a second run replays every effect and calls nothing", %{agent: agent} do
      {:ok, journal} = Journal.Memory.start_link()
      options = [journal: {Journal.Memory, journal}]

      assert {:ok, first} = run(@long_notes, %{"clinic" => "north"}, agent, options)
      calls_after_first = length(calls(agent))
      assert calls_after_first == 3

      assert {:ok, second} = run(@long_notes, %{"clinic" => "north"}, agent, options)
      assert second.value == first.value
      assert length(calls(agent)) == calls_after_first
    end

    test "a run that failed part-way resumes: completed steps are not repeated", %{agent: agent} do
      {:ok, journal} = Journal.Memory.start_link()
      options = [journal: {Journal.Memory, journal}]
      Agent.update(agent, &%{&1 | fail: MapSet.new(["notes[1].visit"])})

      assert {:error, {:failed, _}} = run(@long_notes, %{"clinic" => "north"}, agent, options)
      failed_calls = calls(agent)

      assert {:ok, %{value: %{"ids" => ["v1"]}}} =
               run(@long_notes, %{"clinic" => "north"}, agent, options)

      resumed = Enum.drop(calls(agent), length(failed_calls))

      # Only the step that failed runs again.
      assert Enum.map(resumed, &elem(&1, 0)) == ["notes[1].visit"]
    end

    test "a step whose inputs changed runs afresh", %{agent: agent} do
      {:ok, journal} = Journal.Memory.start_link()
      options = [journal: {Journal.Memory, journal}]
      assert {:ok, _} = run(@long_notes, %{"clinic" => "north"}, agent, options)
      before = length(calls(agent))

      assert {:ok, %{value: %{"ids" => ["v3"]}}} =
               run(@long_notes, %{"clinic" => "south"}, agent, options)

      assert length(calls(agent)) > before
    end
  end

  describe "pre-flight and the gate" do
    test "a tool outside the allowed set refuses the whole program before any call", %{
      agent: agent
    } do
      assert {:error, {:refused, verdict, [problem]}} =
               run(@long_notes, %{"clinic" => "north"}, agent, tools: ["list_visits"])

      assert problem =~ "read_visit"
      refute verdict.ok?
      assert calls(agent) == []
    end

    test "the worst-case fan-out is bounded by the maps' max", %{agent: agent} do
      {:ok, spec} = Program.parse(@long_notes)
      verdict = Program.preflight(spec, effects: %{"list_visits" => :read, "read_visit" => :read})
      assert verdict.max_tool_calls == 1 + 50
      assert verdict.read_only?

      assert {:error, {:refused, _, [message]}} =
               run(@long_notes, %{"clinic" => "north"}, agent, max_tool_calls: 10)

      assert message =~ "51 tool calls"
    end

    test "writes are named, and an undeclared effect counts as a write" do
      {:ok, spec} =
        Program.parse(%{
          "steps" => [
            %{
              "id" => "a",
              "kind" => "tool",
              "tool" => "read_visit",
              "args" => %{"id" => "\"v1\""}
            },
            %{"id" => "b", "kind" => "tool", "tool" => "close_visit", "args" => %{"id" => "a.id"}}
          ]
        })

      verdict = Program.preflight(spec, effects: %{"read_visit" => :read})
      refute verdict.read_only?
      assert verdict.writes == ["close_visit"]
    end

    test "the host's gate rules once on the whole program", %{agent: agent} do
      Agent.update(
        agent,
        &Map.put(&1, :gate, fn verdict -> {:deny, {:writes, verdict.writes}} end)
      )

      assert {:error, {:refused, _verdict, {:deny, {:writes, ["list_visits", "read_visit"]}}}} =
               run(@long_notes, %{"clinic" => "north"}, agent)

      assert calls(agent) == []
    end
  end

  test "inputs are checked against their declarations", %{agent: agent} do
    assert {:error, {:inputs, ["clinic is required"]}} = run(@long_notes, %{}, agent)

    assert {:error, {:inputs, ["clinic must be a string"]}} =
             run(@long_notes, %{"clinic" => 3}, agent)
  end

  test "an invalid document is refused with every problem", %{agent: agent} do
    assert {:error, {:invalid, problems}} = run(%{"steps" => []}, %{}, agent)
    assert [%{path: "steps"}] = problems
  end

  test "a failing FEEL expression fails the run with the step's path", %{agent: agent} do
    document = %{
      "steps" => [
        %{"id" => "n", "kind" => "reduce", "expr" => "[1, 2]"},
        %{
          "id" => "big",
          "kind" => "map",
          "over" => "n",
          "max" => 1,
          "steps" => [%{"id" => "x", "kind" => "reduce", "expr" => "item"}]
        }
      ]
    }

    assert {:error, {:failed, errors}} = run(document, %{}, agent)
    assert inspect(errors) =~ "allows 1"
  end

  test "every step reports Reactor telemetry tagged with the program", %{agent: agent} do
    test = self()
    handler = "program-test-#{inspect(make_ref())}"

    :telemetry.attach(
      handler,
      [:reactor, :step, :run, :stop],
      fn _event, _measurements, metadata, _ -> send(test, {:step, metadata}) end,
      nil
    )

    try do
      assert {:ok, result} = run(@long_notes, %{"clinic" => "north"}, agent)
      # Other tests run programs at the same time, and the handler hears their steps too.
      %{digest: digest} = result
      assert_receive {:step, %{ash_agent_program: ^digest}}
    after
      :telemetry.detach(handler)
    end
  end
end

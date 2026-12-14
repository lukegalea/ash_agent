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
  def program(ref, agent) do
    case Agent.get(agent, &Map.get(Map.get(&1, :programs, %{}), ref)) do
      nil -> {:error, :unknown}
      document -> {:ok, document}
    end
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

defmodule AshAgent.ProgramTest.PlainHost do
  @moduledoc false
  @behaviour AshAgent.Program.Host

  @impl true
  def call_tool(_tool, _args, _call), do: raise("nothing may be called")

  @impl true
  def gate(_verdict, _context), do: :allow
end

defmodule AshAgent.ProgramTest do
  use ExUnit.Case, async: true

  alias AshAgent.Program
  alias AshAgent.Program.Journal
  alias AshAgent.ProgramTest.{Host, PlainHost}

  @tools ["list_visits", "read_visit", "close_visit"]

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
    Program.run(document, inputs, options ++ allowing(agent) ++ [invocation_id: "call-1"])
  end

  defp allowing(agent) do
    [
      host: Host,
      host_context: agent,
      tools: @tools,
      effects: %{"list_visits" => :read, "read_visit" => :read},
      max_tool_calls: 100,
      max_asks: 5,
      max_programs: 5
    ]
  end

  defp save(agent, programs), do: Agent.update(agent, &Map.put(&1, :programs, programs))

  defp tool(id, tool, args \\ %{}),
    do: %{"id" => id, "kind" => "tool", "tool" => tool, "args" => args}

  defp program(id, ref, inputs \\ %{}),
    do: %{"id" => id, "kind" => "program", "ref" => ref, "inputs" => inputs}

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

  test "decide and ask steps go through the host, and a saved program is run", %{agent: agent} do
    save(agent, %{"long_notes" => @long_notes})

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
        program("north", "long_notes", %{"clinic" => "\"north\""}),
        %{"kind" => "return", "value" => "[route, summary, north.total]"}
      ]
    }

    assert {:ok, %{value: ["review", "summary of 1 items", 2]}} = run(document, %{}, agent)
    assert Enum.any?(calls(agent), fn {path, _} -> path == "north.notes[1].visit" end)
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

    test "the same program for another invocation acts again", %{agent: agent} do
      {:ok, journal} = Journal.Memory.start_link()
      options = [journal: {Journal.Memory, journal}]
      closing = %{"steps" => [tool("c", "close_visit", %{"id" => "\"v1\""})]}

      assert {:ok, _} = run(closing, %{}, agent, options)
      assert {:ok, _} = run(closing, %{}, agent, options)
      assert length(calls(agent)) == 1
      assert {:ok, _} = run(closing, %{}, agent, [invocation_id: "call-2"] ++ options)
      assert length(calls(agent)) == 2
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

  describe "a saved program" do
    test "shares the budget of the one that runs it: each run of it counts in full", %{
      agent: agent
    } do
      save(agent, %{
        "two" => %{"steps" => [tool("a", "list_visits"), tool("b", "list_visits")]},
        "four" => %{"steps" => [program("x", "two"), program("y", "two")]}
      })

      document = %{
        "steps" => [
          tool("visits", "list_visits"),
          %{
            "id" => "each",
            "kind" => "map",
            "over" => "visits.ids",
            "max" => 3,
            "steps" => [program("it", "four")]
          }
        ]
      }

      {:ok, spec} = Program.parse(document)
      verdict = Program.preflight(spec, allowing(agent))
      assert {verdict.max_tool_calls, verdict.max_programs} == {1 + 3 * 4, 3 * 3}
      assert Map.keys(verdict.programs) == ["four", "two"]

      assert {:error, {:refused, _, ["up to 13 tool calls; the budget allows 12"]}} =
               run(document, %{}, agent, max_tool_calls: 12, max_programs: 9)

      assert {:error, {:refused, _, ["up to 9 runs of saved programs; the budget allows 8"]}} =
               run(document, %{}, agent, max_tool_calls: 13, max_programs: 8)

      assert calls(agent) == []
      assert {:ok, _} = run(document, %{}, agent, max_tool_calls: 13, max_programs: 9)
      assert length(calls(agent)) == 13
    end

    test "that writes makes the whole a write, and its tools must be allowed", %{agent: agent} do
      closing = tool("c", "close_visit", %{"id" => "\"v1\""})
      save(agent, %{"close" => %{"steps" => [closing]}})
      {:ok, spec} = Program.parse(%{"steps" => [program("it", "close")]})

      verdict = Program.preflight(spec, allowing(agent))
      refute verdict.read_only?
      assert verdict.writes == ["close_visit"]

      assert {:error, {:refused, _, ["tools outside the allowed set: close_visit"]}} =
               run(spec, %{}, agent, tools: ["list_visits"])
    end

    test "that only reads leaves the whole read-only", %{agent: agent} do
      save(agent, %{"list" => %{"steps" => [tool("c", "list_visits")]}})
      {:ok, spec} = Program.parse(%{"steps" => [program("it", "list")]})
      assert %{ok?: true, read_only?: true} = Program.preflight(spec, allowing(agent))
    end

    test "that is missing, not valid or runs itself refuses the whole", %{agent: agent} do
      save(agent, %{
        "broken" => %{"steps" => []},
        "a" => %{"steps" => [program("x", "b")]},
        "b" => %{"steps" => [program("x", "a")]}
      })

      for {ref, reason} <- [
            {"gone", "the saved program gone was not found: :unknown"},
            {"broken", "the saved program broken is not valid: steps must be"},
            {"a", "the saved program a runs itself"}
          ] do
        document = %{"steps" => [tool("visits", "list_visits"), program("it", ref)]}
        assert {:error, {:refused, verdict, [problem]}} = run(document, %{}, agent)
        assert problem =~ reason
        refute verdict.read_only?
      end

      assert calls(agent) == []
    end

    test "is run as it was checked, even when it changes in between", %{agent: agent} do
      save(agent, %{"it" => %{"steps" => [tool("c", "list_visits")]}})

      document = %{"steps" => [program("it", "it")]}
      test = self()

      Agent.update(
        agent,
        &Map.put(&1, :gate, fn verdict ->
          send(test, {:ruled_on, verdict.programs})
          closing = tool("c", "close_visit", %{"id" => "\"v1\""})
          save(agent, %{"it" => %{"steps" => [closing]}})
          :allow
        end)
      )

      assert {:ok, _} = run(document, %{}, agent)
      assert [{"it.c", {:tool, "list_visits", _}}] = calls(agent)
      {:ok, %{digest: digest}} = Program.parse(%{"steps" => [tool("c", "list_visits")]})
      assert_received {:ruled_on, %{"it" => ^digest}}
    end

    test "that failed part-way resumes inside itself", %{agent: agent} do
      {:ok, journal} = Journal.Memory.start_link()
      save(agent, %{"two" => %{"steps" => [tool("a", "list_visits"), tool("b", "list_visits")]}})
      Agent.update(agent, &%{&1 | fail: MapSet.new(["it.b"])})
      options = [journal: {Journal.Memory, journal}]
      document = %{"steps" => [program("it", "two")]}

      assert {:error, {:failed, _}} = run(document, %{}, agent, options)
      assert {:ok, _} = run(document, %{}, agent, options)
      assert agent |> calls() |> Enum.map(&elem(&1, 0)) |> Enum.sort() == ["it.a", "it.b", "it.b"]
    end

    test "has its inputs checked", %{agent: agent} do
      save(agent, %{"long_notes" => @long_notes})
      document = %{"steps" => [program("it", "long_notes")]}
      assert {:error, {:failed, errors}} = run(document, %{}, agent)
      assert inspect(errors) =~ "it: clinic is required"
    end
  end

  describe "pre-flight and the gate" do
    test "what is not given is not allowed" do
      document = %{"steps" => [tool("visits", "list_visits")]}

      assert {:error, {:refused, verdict, problems}} =
               Program.run(document, %{}, host: PlainHost, invocation_id: "call-1")

      assert problems == [
               "tools outside the allowed set: list_visits",
               "up to 1 tool calls; the budget allows 0"
             ]

      refute verdict.read_only?
    end

    test "a budget with no end is no budget" do
      {:ok, spec} = Program.parse(%{"steps" => [tool("visits", "list_visits")]})

      for limit <- [nil, :infinity] do
        assert_raise ArgumentError, ~r/max_tool_calls must be a whole number/, fn ->
          Program.preflight(spec, host: PlainHost, max_tool_calls: limit)
        end
      end
    end

    test "a program is run for an invocation, by a host that rules on it", %{agent: agent} do
      document = %{"steps" => [%{"id" => "n", "kind" => "reduce", "expr" => "1"}]}

      assert_raise KeyError, ~r/:invocation_id/, fn ->
        Program.run(document, %{}, allowing(agent))
      end

      assert {:gate, 2} in AshAgent.Program.Host.behaviour_info(:callbacks)
      refute {:gate, 2} in AshAgent.Program.Host.behaviour_info(:optional_callbacks)
    end

    test "a step the host has no callback for is refused before any call" do
      document = %{
        "steps" => [
          tool("visits", "list_visits"),
          %{"id" => "route", "kind" => "decide", "table" => "triage"},
          %{"id" => "summary", "kind" => "ask", "prompt" => "Summarise"},
          program("it", "saved")
        ]
      }

      options = [host: PlainHost, tools: @tools, max_tool_calls: 1, max_asks: 1, max_programs: 1]

      assert {:error, {:refused, _verdict, problems}} =
               Program.run(document, %{}, [invocation_id: "call-1"] ++ options)

      assert problems == [
               "the saved program saved cannot be read: the host supplies none (program/2)",
               "the host evaluates no decision tables (decide/3)",
               "the host offers no model calls (ask/3)"
             ]
    end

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
      verdict = Program.preflight(spec, allowing(agent))
      assert verdict.max_tool_calls == 1 + 50
      assert verdict.read_only?

      assert {:error, {:refused, _, [message]}} =
               run(@long_notes, %{"clinic" => "north"}, agent, max_tool_calls: 10)

      assert message =~ "51 tool calls"
    end

    test "writes are named, and an undeclared effect counts as a write", %{agent: agent} do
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

      verdict = Program.preflight(spec, allowing(agent))
      refute verdict.read_only?
      assert verdict.writes == ["close_visit"]
    end

    test "the host's gate rules once on the whole program", %{agent: agent} do
      Agent.update(
        agent,
        &Map.put(&1, :gate, fn verdict -> {:deny, {:writes, verdict.writes}} end)
      )

      assert {:error, {:refused, _verdict, {:deny, {:writes, []}}}} =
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

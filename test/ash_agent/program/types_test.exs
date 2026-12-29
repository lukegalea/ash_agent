# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.TypesTest.Host do
  @moduledoc false
  @behaviour AshAgent.Program.Host

  @impl true
  def call_tool(tool, args, %{host_context: %{pid: pid} = host}) do
    send(pid, {:called, tool, args})

    case Map.fetch(host.answers, tool) do
      {:ok, fun} when is_function(fun) -> fun.()
      {:ok, answer} -> {:ok, answer}
      :error -> {:ok, nil}
    end
  end

  @impl true
  def program(ref, host), do: Map.fetch(host.programs, ref)

  @impl true
  def ask(_prompt, _value, _call), do: {:ok, "an answer"}

  @impl true
  def gate(_verdict, _host), do: :allow
end

defmodule AshAgent.Program.TypesTest do
  @moduledoc "What a program's steps may take from each other, by the types their actions declare."
  use ExUnit.Case, async: true

  alias AshAgent.Program
  alias AshAgent.Program.Journal
  alias AshAgent.Program.TypesTest.Host
  alias AshAgent.Test.Program.Visits

  @names ~w(list refer read_visit read_many wait maybe nothing look_up look_up_text close)a
  @actions Map.new(@names, &{Atom.to_string(&1), {Visits, &1}})
  @listed %{"ids" => ["v1", "v2"], "count" => 2}

  defp tool(id, tool, args \\ %{}),
    do: %{"id" => id, "kind" => "tool", "tool" => tool, "args" => args}

  defp options(options) do
    host = %{
      pid: self(),
      answers: Keyword.get(options, :answers, %{}),
      programs: Keyword.get(options, :programs, %{})
    }

    [
      host: Host,
      host_context: host,
      invocation_id: Keyword.get(options, :invocation_id, "call-1"),
      journal: options[:journal],
      tools: Enum.map(@names, &Atom.to_string/1) ++ ["other"],
      max_tool_calls: 100,
      max_asks: 5,
      max_programs: 5
    ] ++ if(options[:actions] == :none, do: [], else: [actions: options[:actions] || @actions])
  end

  defp check(steps, options \\ []) do
    {:ok, spec} =
      Program.parse(%{"inputs" => Keyword.get(options, :inputs, %{}), "steps" => steps})

    Program.preflight(spec, options(options))
  end

  defp run(steps, options), do: Program.run(%{"steps" => steps}, %{}, options(options))

  defp answered(tool, answer), do: run([tool("a", tool)], answers: %{tool => answer})

  # What passing `expr`, of the listed visits, to `tool`'s `arg` comes to.
  defp passing(expr, tool, arg) do
    case check([tool("visits", "list"), tool("next", tool, %{arg => expr})]) do
      %{ok?: false, problems: [problem]} -> {:refused, problem}
      %{ok?: true, unverified: [found]} -> {:unverified, found}
      %{ok?: true, unverified: []} -> :proved
    end
  end

  describe "before anything runs" do
    test "what fits is proved" do
      assert :proved = passing("visits.ids", "read_many", "ids")
      assert :proved = passing("visits.ids[1]", "read_visit", "id")
      assert :proved = passing("visits.ids[item != \"v1\"]", "read_many", "ids")
      assert :proved = passing("for id in visits.ids return id", "read_many", "ids")
      assert :proved = passing("visits.count", "wait", "minutes")
      assert :proved = passing("visits.count", "wait", "hours")
      # A subtype is what it is a subtype of.
      assert :proved = passing("visits.open", "read_many", "ids")
      assert :proved = passing("visits", "wait", "page")
      assert :proved = passing("{count: visits.count}", "wait", "page")
    end

    test "another kind, another named type and a field that is not there are refused" do
      assert {:refused, problem} = passing("visits.ids", "read_visit", "id")

      assert problem ==
               "steps[1].args.id: `visits.ids` is a list, and a string is needed"

      assert {:refused, _} = passing("visits.ids[1]", "read_many", "ids")
      assert {:refused, _} = passing("visits.note", "wait", "minutes")
      assert {:refused, _} = passing("visits.count", "read_visit", "id")
      assert {:refused, _} = passing("visits", "wait", "minutes")

      assert {:refused, problem} = passing("visits.patient", "read_visit", "id")
      assert problem =~ "PatientId"
      assert problem =~ "VisitId"

      assert {:refused, _} =
               passing("for v in visits.ids return visits.patient", "read_many", "ids")

      assert {:refused, problem} = passing("visits.notes", "wait", "minutes")
      assert problem =~ "reads notes, which is not a declared field"
      assert {:refused, _} = passing("visits.count.total", "wait", "minutes")
      assert {:refused, problem} = passing("{count: visits.note}", "wait", "page")
      assert problem =~ "has a field count"
    end

    test "what nothing proves is reported as unverified, never as a match" do
      # Narrower than what is given.
      assert {:unverified, _} = passing("visits.note", "read_visit", "id")
      assert {:unverified, _} = passing("visits.note", "wait", "token")
      assert {:unverified, _} = passing("visits.share", "wait", "minutes")
      # Types that are not compared, computed values, and an index that could be a filter.
      assert {:unverified, _} = passing("visits.seen_on", "wait", "until")
      assert {:unverified, _} = passing("visits.count + 1", "wait", "minutes")
      assert {:unverified, _} = passing("visits.ids[visits.count]", "read_visit", "id")
      assert {:unverified, _} = passing("{note: visits.note}", "wait", "page")
      # An input the action does not have.
      assert {:unverified, _} = passing("visits.count", "wait", "hour")
    end

    test "a tool whose output is not declared is named, and what comes of it is unverified" do
      for {tool, actions} <- [
            {"other", @actions},
            {"nothing", @actions},
            {"list", Map.delete(@actions, "list")}
          ] do
        verdict =
          check([tool("a", tool), tool("b", "read_visit", %{"id" => "a.id"})], actions: actions)

        assert %{ok?: true, unknown_outputs: [^tool], unverified: [found]} = verdict
        assert found == "steps[1].args.id: `a.id` has no declared type"
      end
    end

    test "a model call, a switch and a program input typed any are unverified" do
      ask = %{"id" => "a", "kind" => "ask", "prompt" => "which?"}

      switch = %{
        "id" => "a",
        "kind" => "switch",
        "cases" => [%{"when" => "true", "steps" => [tool("inner", "read_visit")]}]
      }

      for step <- [ask, switch] do
        assert %{ok?: true, unverified: [_]} =
                 check([step, tool("b", "read_visit", %{"id" => "a"})])
      end

      step = [tool("b", "read_visit", %{"id" => "given"})]
      assert %{ok?: true, unverified: [_]} = check(step, inputs: %{"given" => %{}})

      assert %{ok?: false} = check(step, inputs: %{"given" => %{"type" => "integer"}})
    end

    test "types reach into maps, filters, switches and saved programs" do
      map = fn over, arg ->
        [
          tool("visits", "list"),
          %{
            "id" => "each",
            "kind" => "map",
            "over" => over,
            "as" => "one",
            "max" => 5,
            "steps" => [tool("read", "read_visit", %{"id" => arg})]
          }
        ]
      end

      assert %{ok?: true, unverified: []} = check(map.("visits.ids", "one"))

      assert %{ok?: false, problems: [problem]} = check(map.("visits.ids", "visits.count"))
      assert problem =~ "steps[1].steps[0].args.id"
      assert %{ok?: false, problems: [problem]} = check(map.("visits.note", "\"v1\""))
      assert problem =~ "steps[1].over: `visits.note` is a string, and a list is needed"

      # A map gives a list of what its body emits.
      next = [tool("n", "wait", %{"minutes" => "each"})]
      assert %{ok?: false} = check(map.("visits.ids", "one") ++ next)

      filter = %{"id" => "f", "kind" => "filter", "over" => "visits.ids", "where" => "true"}
      into = &[tool("visits", "list"), filter, tool("n", &1, %{&2 => "f"})]
      assert %{ok?: true, unverified: []} = check(into.("read_many", "ids"))
      assert %{ok?: false} = check(into.("read_visit", "id"))

      body = [tool("n", "read_visit", %{"id" => "visits.count"})]

      switch = %{
        "id" => "s",
        "kind" => "switch",
        "cases" => [%{"when" => "true", "steps" => [tool("m", "nothing")]}],
        "default" => %{"steps" => body}
      }

      assert %{ok?: false} = check([tool("visits", "list"), switch])

      saved = %{
        "inputs" => %{"many" => %{"type" => "integer"}},
        "steps" => [tool("visits", "list") | body]
      }

      call = %{"id" => "p", "kind" => "program", "ref" => "saved", "inputs" => %{"many" => "1"}}
      assert %{ok?: false, problems: [problem]} = check([call], programs: %{"saved" => saved})
      assert problem =~ "saved: steps[1].args.id"

      saved = %{saved | "steps" => [tool("visits", "list")]}
      call = [tool("v", "list"), put_in(call, ["inputs", "many"], "v.ids")]
      assert %{ok?: false} = check(call, programs: %{"saved" => saved})
    end

    test "a type that holds itself is compared until it does" do
      check = &check([tool("r", "refer"), tool("n", "wait", %{"minutes" => &1})])
      assert %{ok?: false} = check.("r.ward")
      assert %{ok?: true, unverified: [_]} = check.("r.from.ward")
      assert {:ok, _} = answered("refer", %{"ward" => "a", "from" => %{"ward" => "b"}})
      assert {:error, _} = answered("refer", %{"ward" => "a", "from" => %{"ward" => 1}})
    end

    test "a literal that cannot fit is refused, and one that may is not reported" do
      assert %{ok?: false} = check([tool("a", "wait", %{"minutes" => "\"soon\""})])
      assert %{ok?: false} = check([tool("a", "wait", %{"minutes" => [1]})])
      assert %{ok?: true, unverified: []} = check([tool("a", "wait", %{"minutes" => 5})])
      assert %{ok?: true, unverified: []} = check([tool("a", "read_visit", %{"id" => "\"v1\""})])
      assert %{ok?: true, unverified: []} = check([tool("a", "wait", %{"minutes" => nil})])
    end

    test "a refused program calls nothing" do
      steps = [tool("visits", "list"), tool("n", "read_visit", %{"id" => "visits.ids"})]
      assert {:error, {:refused, %{ok?: false}, [_]}} = run(steps, answers: %{"list" => @listed})
      refute_received {:called, _, _}
    end

    test "an action that does not exist is the host's mistake, and raises" do
      assert_raise ArgumentError, ~r/list_all for list/, fn ->
        check([tool("a", "list")], actions: %{"list" => {Visits, :list_all}})
      end
    end
  end

  describe "a host that names no actions" do
    test "runs the programs it ran, and is told that nothing is known of them" do
      steps = [tool("visits", "list"), tool("n", "read_visit", %{"id" => "visits.ids"})]
      answers = %{"list" => %{"ids" => 7}, "read_visit" => %{"ok" => false}}

      assert {:ok, result} = run(steps, actions: :none, answers: answers)
      assert result.value == %{"ok" => false}
      assert result.verdict.unknown_outputs == ["list", "read_visit"]
      assert [_] = result.verdict.unverified
    end

    test "is not refused for what its inputs' own types say" do
      filter = %{"id" => "f", "kind" => "filter", "over" => "given", "where" => "true"}
      inputs = %{"given" => %{"type" => "string", "required" => false}}
      assert %{ok?: true} = check([filter], actions: :none, inputs: inputs)
      assert %{ok?: false} = check([filter], inputs: inputs)
    end
  end

  describe "a tool's answer" do
    test "of its declared type is what the next step reads, as the tool gave it" do
      for answer <- [
            @listed,
            %{ids: ["v1"], count: 1, seen_on: ~D[2026-01-01], share: 1},
            Map.put(@listed, "seen_on", "2026-01-01")
          ] do
        assert {:ok, %{value: ^answer}} = answered("list", answer)
      end

      assert {:ok, %{value: nil}} = answered("maybe", nil)
      assert {:ok, %{value: []}} = answered("read_many", [])
      assert {:ok, _} = answered("nothing", %{"anything" => 1})
    end

    test "of another type fails the step, and nothing after it runs" do
      for {tool, answer} <- [
            {"list", nil},
            {"list", "text"},
            {"list", []},
            {"list", %{}},
            {"list", %{@listed | "count" => nil}},
            {"list", %{@listed | "count" => "2"}},
            {"list", %{@listed | "ids" => "v1"}},
            {"list", %{@listed | "ids" => ["v1", nil]}},
            {"list", %{@listed | "ids" => ["p1"]}},
            {"list", Map.put(@listed, "seen_on", "soon")},
            {"list", {:ok, @listed}},
            {"read_many", [1, -1]},
            {"read_many", %{}},
            {"wait", "true"},
            {"maybe", 5}
          ] do
        steps = [tool("a", tool), tool("b", "nothing", %{"x" => "a"})]
        assert {:error, {:failed, error}} = run(steps, answers: %{tool => answer})
        assert Exception.message(error) =~ "a: the answer is not the type its action declares"
        assert_received {:called, ^tool, _}
        refute_received {:called, "nothing", _}
      end
    end
  end

  describe "an answer that means failure" do
    test "is one when the action's result checks refuse it, as a map or as JSON text" do
      assert {:ok, _} = answered("look_up", %{"ok" => true})

      for answer <- [%{"ok" => false}, %{ok: false}] do
        assert {:error, {:failed, error}} = answered("look_up", answer)
        assert Exception.message(error) =~ "the register did not close it"
      end

      # `look_up` declares a map, so its text is refused for its type; one that declares text
      # is checked as the JSON it is.
      assert {:error, {:failed, _}} = answered("look_up", ~s({"ok": false}))
      assert {:ok, _} = answered("look_up_text", ~s({"ok": true}))
      assert {:error, {:failed, error}} = answered("look_up_text", ~s({"ok": false}))
      assert Exception.message(error) =~ "the register did not close it"
    end

    test "a check that raises or gives no ruling refuses, and quotes nothing" do
      assert {:error, {:failed, error}} = answered("look_up", %{"raise" => true})
      assert Exception.message(error) =~ "raised"
      refute Exception.message(error) =~ "SYNTHETIC-SECRET"

      assert {:error, {:failed, error}} = answered("look_up", %{"other" => 1})
      assert Exception.message(error) =~ "no ruling"
    end

    test "asked again: a lookup is called again, an effect never is" do
      for {tool, again?} <- [{"look_up", true}, {"close", false}] do
        {:ok, agent} = Journal.Memory.start_link()
        journal = {Journal.Memory, agent}
        steps = [tool("a", tool)]

        assert {:error, {:failed, _}} =
                 run(steps, journal: journal, answers: %{tool => %{"ok" => false}})

        assert_received {:called, ^tool, _}
        second = run(steps, journal: journal, answers: %{tool => %{"ok" => true}})

        if again? do
          assert {:ok, %{value: %{"ok" => true}}} = second
          assert_received {:called, ^tool, _}
        else
          # The recorded answer is refused again.
          assert {:error, {:failed, _}} = second
          refute_received {:called, ^tool, _}
        end
      end
    end

    test "an error a tool returns is an error, as before, and is not recorded" do
      {:ok, agent} = Journal.Memory.start_link()
      journal = {Journal.Memory, agent}
      steps = [tool("a", "close")]
      lost = fn -> {:error, "unavailable"} end
      assert {:error, {:failed, _}} = run(steps, journal: journal, answers: %{"close" => lost})
      assert {:ok, _} = run(steps, journal: journal, answers: %{"close" => %{"ok" => true}})
    end
  end
end

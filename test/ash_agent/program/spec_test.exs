# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.SpecTest do
  use ExUnit.Case, async: true

  alias AshAgent.Program
  alias AshAgent.Program.{Compiler, Feel, Spec}

  defp problems(document) do
    assert {:error, problems} = Spec.parse(document)
    Map.new(problems, &{&1.path, &1.message})
  end

  test "a valid document parses, and its digest ignores key order and atom keys" do
    document = %{
      "steps" => [
        %{"id" => "a", "kind" => "tool", "tool" => "list_visits"},
        %{"kind" => "return", "value" => "a"}
      ]
    }

    assert {:ok, spec} = Spec.parse(document)

    assert {:ok, again} =
             Spec.parse(%{
               steps: [
                 %{tool: "list_visits", kind: "tool", id: "a"},
                 %{value: "a", kind: "return"}
               ]
             })

    assert spec.digest == again.digest
  end

  test "every problem is reported with its path" do
    found =
      problems(%{
        "steps" => [
          %{"id" => "Bad", "kind" => "tool", "tool" => "x"},
          %{"id" => "a", "kind" => "tool"},
          %{"id" => "a", "kind" => "reduce", "expr" => "1"},
          %{"id" => "b", "kind" => "reduce", "expr" => "missing + 1"},
          %{"id" => "c", "kind" => "reduce", "expr" => "1 +"},
          %{
            "id" => "d",
            "kind" => "map",
            "over" => "[1]",
            "steps" => [%{"id" => "e", "kind" => "reduce", "expr" => "item"}]
          },
          %{"id" => "f", "kind" => "delegate"},
          %{"kind" => "return", "value" => "a"},
          %{"id" => "g", "kind" => "reduce", "expr" => "1"}
        ]
      })

    assert found["steps[0].id"] =~ "not valid"
    assert found["steps[1].tool"] =~ "required"
    assert found["steps[2].id"] =~ "already used"
    assert found["steps[3].expr"] =~ "missing"
    assert found["steps[4].expr"] =~ "not valid FEEL"
    assert found["steps[5].max"] =~ "required"
    assert found["steps[6].kind"] =~ "D6"
    assert found["steps[7]"] =~ "last"
  end

  test "a body's steps are not visible after it; the map's id is" do
    found =
      problems(%{
        "steps" => [
          %{
            "id" => "m",
            "kind" => "map",
            "over" => "[1, 2]",
            "max" => 2,
            "steps" => [%{"id" => "inner", "kind" => "reduce", "expr" => "item * 2"}]
          },
          %{"id" => "after", "kind" => "reduce", "expr" => "inner"}
        ]
      })

    assert found["steps[1].expr"] =~ "inner"

    assert {:ok, _} =
             Spec.parse(%{
               "steps" => [
                 %{
                   "id" => "m",
                   "kind" => "map",
                   "over" => "[1, 2]",
                   "max" => 2,
                   "steps" => [%{"id" => "inner", "kind" => "reduce", "expr" => "item * 2"}]
                 },
                 %{"id" => "after", "kind" => "reduce", "expr" => "sum(m)"}
               ]
             })
  end

  test "a nested map must not shadow the element name around it" do
    found =
      problems(%{
        "steps" => [
          %{
            "id" => "outer",
            "kind" => "map",
            "over" => "[[1]]",
            "max" => 1,
            "steps" => [
              %{
                "id" => "inner",
                "kind" => "map",
                "over" => "item",
                "max" => 1,
                "steps" => [%{"id" => "x", "kind" => "reduce", "expr" => "item"}]
              }
            ]
          }
        ]
      })

    assert found["steps[0].steps[0].as"] =~ "already a name"
  end

  test "names used inside a list filter may be fields of the item" do
    assert {:ok, expr} = Feel.parse("visits[clinic = \"north\" and length > n]")
    assert MapSet.to_list(expr.refs) == ["visits"]
    assert MapSet.equal?(expr.lenient_refs, MapSet.new(["clinic", "length", "n"]))

    assert {:ok, %{refs: refs}} = Feel.parse("for v in visits return v.id + suffix")
    assert MapSet.equal?(refs, MapSet.new(["visits", "suffix"]))
  end

  test "FEEL values come back as plain Elixir data" do
    {:ok, expr} = Feel.parse("{n: count(xs), avg: mean(xs), names: for x in xs return string(x)}")

    assert {:ok, %{"n" => 3, "avg" => 2, "names" => ["1", "2", "3"]}} =
             Feel.evaluate(expr, %{"xs" => [1, 2, 3]})

    assert {:ok, 2.5} = Feel.evaluate(elem(Feel.parse("x / 2"), 1), %{x: 5})
  end

  describe "the compiled program" do
    @nested %{
      "inputs" => %{"limit" => %{"type" => "integer"}},
      "steps" => [
        %{"id" => "lists", "kind" => "reduce", "expr" => "[[1, 2], [3]]"},
        %{
          "id" => "outer",
          "kind" => "map",
          "over" => "lists",
          "as" => "row",
          "max" => 5,
          "steps" => [
            %{
              "id" => "inner",
              "kind" => "map",
              "over" => "row",
              "as" => "cell",
              "max" => 5,
              "steps" => [%{"id" => "scaled", "kind" => "reduce", "expr" => "cell * limit"}]
            },
            %{
              "id" => "pick",
              "kind" => "switch",
              "cases" => [
                %{
                  "when" => "count(inner) > 1",
                  "steps" => [%{"id" => "total", "kind" => "reduce", "expr" => "sum(inner)"}]
                }
              ],
              "default" => %{
                "steps" => [%{"id" => "single", "kind" => "reduce", "expr" => "inner[1]"}]
              }
            }
          ]
        },
        %{"kind" => "return", "value" => "outer"}
      ]
    }

    test "has no anonymous function anywhere: every step is a module" do
      {:ok, spec} = Spec.parse(@nested)
      {:ok, compiled} = Compiler.compile(spec)

      impls = implementations(compiled.reactor.steps)
      assert impls != []

      for impl <- impls do
        assert is_atom(impl), "step implementation #{inspect(impl)} is not a module"

        assert impl == Reactor.Step.Map or
                 String.starts_with?(inspect(impl), "AshAgent.Program.Steps.")
      end

      refute Enum.any?(impls, &(&1 == Reactor.Step.AnonFn))
      refute inspect(compiled.reactor, limit: :infinity) =~ "#Function<"
    end

    test "nested maps and a switch in a map run, with outer inputs in scope" do
      assert {:ok, %{value: [30, 30]}} =
               Program.run(@nested, %{"limit" => 10},
                 host: AshAgent.ProgramTest.Host,
                 invocation_id: "call-1"
               )
    end

    test "renders as Mermaid" do
      {:ok, spec} = Spec.parse(@nested)
      assert {:ok, mermaid} = Program.to_mermaid(spec)
      assert mermaid =~ "flowchart"
    end

    test "the JSON Schema names every step kind but delegate" do
      schema = Program.json_schema()

      kinds =
        for variant <- schema["$defs"]["step"]["oneOf"],
            do: variant["properties"]["kind"]["const"]

      assert Enum.sort(kinds) == Enum.sort(Spec.kinds() -- ["delegate", "return"])
    end
  end

  defp implementations(steps) do
    Enum.flat_map(steps, fn step ->
      {module, options} =
        case step.impl do
          {module, options} -> {module, options}
          module -> {module, []}
        end

      nested =
        cond do
          module == Reactor.Step.Map ->
            implementations(Keyword.get(options, :steps, []))

          module == AshAgent.Program.Steps.Each ->
            implementations(options[:body].reactor.steps)

          module == AshAgent.Program.Steps.Branch ->
            bodies = Enum.map(options[:cases], &elem(&1, 1)) ++ List.wrap(options[:default])
            Enum.flat_map(bodies, &implementations(&1.reactor.steps))

          true ->
            []
        end

      [module | nested]
    end)
  end
end

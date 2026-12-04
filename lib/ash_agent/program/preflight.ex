# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Preflight do
  @moduledoc """
  The check of a whole tool program before any of it runs: something a sandbox
  that runs code cannot do, because here the program is data.

    * **Tools.** Every tool the program names must be in the allowed set (the run's
      narrowed toolset).
    * **Effects.** The tools' declared effects are combined. A program whose tools
      all read is read-only; any other effect (including an undeclared one) is a
      write, and the verdict names the writing tools.
    * **Fan-out.** The most calls the program can make: each step counts once,
      times the `max` of every map around it; a switch counts its largest body.
      The worst case must fit the budget.

  The verdict is data. The host rules on it once, for the whole program
  (`c:AshAgent.Program.Host.gate/2`), instead of per step.
  """

  alias AshAgent.Program.Spec
  alias AshAgent.Program.Spec.Step

  defmodule Verdict do
    @moduledoc "What a program could do at most, and what is wrong with it."
    defstruct [
      :digest,
      ok?: true,
      read_only?: true,
      tools: [],
      writes: [],
      programs: [],
      tables: [],
      max_tool_calls: 0,
      max_asks: 0,
      max_decisions: 0,
      max_programs: 0,
      problems: []
    ]

    @type t :: %__MODULE__{
            digest: String.t(),
            ok?: boolean(),
            read_only?: boolean(),
            tools: [String.t()],
            writes: [String.t()],
            programs: [String.t()],
            tables: [String.t()],
            max_tool_calls: non_neg_integer(),
            max_asks: non_neg_integer(),
            max_decisions: non_neg_integer(),
            max_programs: non_neg_integer(),
            problems: [String.t()]
          }
  end

  @doc """
  Checks `spec`. Options:

    * `:tools`: the allowed tool names (a list), or `:any`. Default `:any`.
    * `:effects`: tool name to `:read` or another effect. A tool with no entry is
      treated as writing.
    * `:max_tool_calls`, `:max_asks`: budgets for the worst case. Default: no limit.
  """
  @spec check(Spec.t(), keyword()) :: Verdict.t()
  def check(%Spec{} = spec, options \\ []) do
    counts = count(spec.steps, 1)
    names = names(spec.steps)
    allowed = Keyword.get(options, :tools, :any)
    effects = Keyword.get(options, :effects, %{})

    tools = names.tools |> MapSet.to_list() |> Enum.sort()
    writes = Enum.reject(tools, &(Map.get(effects, &1) == :read))

    problems =
      []
      |> check_tools(tools, allowed)
      |> check_budget(:max_tool_calls, counts.tool, options, "tool calls")
      |> check_budget(:max_asks, counts.ask, options, "model calls")

    %Verdict{
      digest: spec.digest,
      ok?: problems == [],
      read_only?: writes == [],
      tools: tools,
      writes: writes,
      programs: names.programs |> MapSet.to_list() |> Enum.sort(),
      tables: names.tables |> MapSet.to_list() |> Enum.sort(),
      max_tool_calls: counts.tool,
      max_asks: counts.ask,
      max_decisions: counts.decide,
      max_programs: counts.program,
      problems: Enum.reverse(problems)
    }
  end

  defp check_tools(problems, _tools, :any), do: problems

  defp check_tools(problems, tools, allowed) do
    allowed = MapSet.new(allowed, &to_string/1)

    case Enum.reject(tools, &MapSet.member?(allowed, &1)) do
      [] -> problems
      outside -> ["tools outside the allowed set: #{Enum.join(outside, ", ")}" | problems]
    end
  end

  defp check_budget(problems, key, worst, options, label) do
    case Keyword.get(options, key) do
      nil -> problems
      limit when worst <= limit -> problems
      limit -> ["up to #{worst} #{label}; the budget allows #{limit}" | problems]
    end
  end

  @zero %{tool: 0, ask: 0, decide: 0, program: 0}

  defp count(steps, factor), do: Enum.reduce(steps, @zero, &add(&2, count_step(&1, factor)))

  defp count_step(%Step{kind: :tool}, factor), do: %{@zero | tool: factor}
  defp count_step(%Step{kind: :ask}, factor), do: %{@zero | ask: factor}
  defp count_step(%Step{kind: :decide}, factor), do: %{@zero | decide: factor}
  defp count_step(%Step{kind: :program}, factor), do: %{@zero | program: factor}
  defp count_step(%Step{kind: :map} = step, factor), do: count(step.steps, factor * step.max)

  defp count_step(%Step{kind: :switch} = step, factor) do
    (Enum.map(step.cases, & &1.body) ++ List.wrap(step.default))
    |> Enum.map(&count(&1.steps, factor))
    |> Enum.reduce(@zero, fn counts, acc ->
      Map.merge(acc, counts, fn _k, a, b -> max(a, b) end)
    end)
  end

  defp count_step(%Step{}, _factor), do: @zero

  defp add(a, b), do: Map.merge(a, b, fn _k, x, y -> x + y end)

  defp names(steps) do
    Enum.reduce(
      steps,
      %{tools: MapSet.new([]), programs: MapSet.new([]), tables: MapSet.new([])},
      fn step, acc ->
        acc =
          case step.kind do
            :tool -> %{acc | tools: MapSet.put(acc.tools, step.tool)}
            :program -> %{acc | programs: MapSet.put(acc.programs, step.ref)}
            :decide -> %{acc | tables: MapSet.put(acc.tables, step.table)}
            _ -> acc
          end

        bodies =
          case step.kind do
            :map ->
              [step.steps]

            :switch ->
              Enum.map(step.cases, & &1.body.steps) ++
                if(step.default, do: [step.default.steps], else: [])

            _ ->
              []
          end

        Enum.reduce(bodies, acc, fn body, acc ->
          inner = names(body)

          %{
            tools: MapSet.union(acc.tools, inner.tools),
            programs: MapSet.union(acc.programs, inner.programs),
            tables: MapSet.union(acc.tables, inner.tables)
          }
        end)
      end
    )
  end
end

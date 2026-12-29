# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Preflight do
  @moduledoc """
  The check of a whole tool program before any of it runs: something a sandbox
  that runs code cannot do, because here the program is data.

    * **Saved programs.** Every program it runs is asked of the host
      (`c:AshAgent.Program.Host.program/2`) and checked as part of it, and so are the ones
      those run. One that cannot be found, is not valid, or runs itself refuses the whole.
    * **Tools.** Every tool named, here or in a saved program, must be in the allowed set
      (the run's narrowed toolset).
    * **Effects.** The tools' declared effects are combined. A program whose tools
      all read is read-only; any other effect (including an undeclared one) is a
      write, and the verdict names the writing tools.
    * **Fan-out.** The most calls the program can make: each step counts once,
      times the `max` of every map around it; a switch counts its largest body; a saved
      program counts all of its own each time it runs. The worst case must fit the budget,
      so programs cannot use more between them than the one that was checked may.
    * **Callbacks.** A step that needs a callback the host does not have is refused here,
      not half-way through.

    * **Types.** What a step takes from another must fit, by the types their actions declare
      (`AshAgent.Program.Types`). The verdict names every tool whose output is not declared
      (`unknown_outputs`) and every reference nothing proves (`unverified`): neither refuses the
      program, and neither is a match. A host that wants every step proved refuses on them in
      its gate. Without `:actions` no type is known, so everything is unverified and nothing is
      refused for its type.

  What is not given is not allowed: no tools, and a budget of none.

  The verdict is data. The host rules on it once, for the whole program
  (`c:AshAgent.Program.Host.gate/2`), instead of per step.
  """

  alias AshAgent.Program.{Spec, Types}
  alias AshAgent.Program.Spec.Step

  defmodule Verdict do
    @moduledoc """
    What a program could do at most, the saved programs it runs included, and what is wrong
    with it. `programs` has the digest of each saved program by its `ref`.
    """
    defstruct [
      :digest,
      ok?: false,
      read_only?: false,
      tools: [],
      writes: [],
      programs: %{},
      tables: [],
      max_tool_calls: 0,
      max_asks: 0,
      max_decisions: 0,
      max_programs: 0,
      unknown_outputs: [],
      unverified: [],
      problems: []
    ]

    @type t :: %__MODULE__{
            digest: String.t(),
            ok?: boolean(),
            read_only?: boolean(),
            tools: [String.t()],
            writes: [String.t()],
            programs: %{String.t() => String.t()},
            tables: [String.t()],
            max_tool_calls: non_neg_integer(),
            max_asks: non_neg_integer(),
            max_decisions: non_neg_integer(),
            max_programs: non_neg_integer(),
            unknown_outputs: [String.t()],
            unverified: [String.t()],
            problems: [String.t()]
          }
  end

  @doc """
  Checks `spec`. Options:

    * `:host` (required): the module implementing `AshAgent.Program.Host`.
    * `:host_context`: passed to the host when it is asked for a saved program.
    * `:tools`: the allowed tool names. Default: none.
    * `:effects`: tool name to `:read` or another effect. A tool with no entry is
      treated as writing.
    * `:actions`: tool name to `{resource, action}`, the Ash action the tool runs, whose
      declared types its steps are held to. The tool's `args` are that action's inputs by
      name. A tool with no entry has no declared type.
    * `:max_tool_calls`, `:max_asks`, `:max_decisions`, `:max_programs`: the most tool calls,
      model calls, decision tables evaluated and runs of saved programs the worst case may
      make. Default: 0.
  """
  @spec check(Spec.t(), keyword()) :: Verdict.t()
  def check(%Spec{} = spec, options), do: spec |> resolve(options) |> elem(0)

  @doc false
  # The verdict, and the saved programs it was reached with, by `ref`.
  @spec resolve(Spec.t(), keyword()) :: {Verdict.t(), %{String.t() => Spec.t()}}
  def resolve(%Spec{} = spec, options) do
    host = Keyword.fetch!(options, :host)
    Code.ensure_loaded!(host)

    state = %{
      host: host,
      context: Keyword.get(options, :host_context),
      specs: %{},
      totals: %{},
      problems: []
    }

    {total, state} = measure(spec, [], state)
    effects = Keyword.get(options, :effects, %{})
    tools = Enum.sort(total.tools)
    writes = Enum.reject(tools, &(Map.get(effects, &1) == :read))
    actions = Types.actions(options)
    types = check_types(spec, actions, state.specs)

    problems =
      state.problems
      |> check_callback(host, :decide, 3, total.decide, "evaluates no decision tables")
      |> check_callback(host, :ask, 3, total.ask, "offers no model calls")
      |> check_tools(tools, Keyword.get(options, :tools, []))
      |> check_budget(:max_tool_calls, total.tool, options, "tool calls")
      |> check_budget(:max_asks, total.ask, options, "model calls")
      |> check_budget(:max_decisions, total.decide, options, "decisions")
      |> check_budget(:max_programs, total.program, options, "runs of saved programs")
      |> check_types_fit(types, Keyword.has_key?(options, :actions))

    verdict = %Verdict{
      digest: spec.digest,
      ok?: problems == [],
      # A saved program that could not be read may write.
      read_only?: writes == [] and state.problems == [],
      tools: tools,
      writes: writes,
      programs: Map.new(state.specs, fn {ref, child} -> {ref, child.digest} end),
      tables: Enum.sort(total.tables),
      max_tool_calls: total.tool,
      max_asks: total.ask,
      max_decisions: total.decide,
      max_programs: total.program,
      unknown_outputs: Types.unknown_outputs(tools, actions),
      unverified: types.unverified,
      problems: Enum.reverse(problems)
    }

    {verdict, state.specs}
  end

  # What one run of `spec` does at most. Each saved program is read and measured once, however
  # often it runs; `stack` is the programs being measured around it.
  defp measure(spec, stack, state) do
    state =
      spec.steps
      |> refs()
      |> Enum.reduce(state, &measure_saved(&1, stack, &2))

    {count(spec.steps, 1, state.totals), state}
  end

  # One measured on the way to another is not asked for again: the host could answer with
  # something else, and what was counted would not be what runs.
  defp measure_saved(ref, _stack, state) when is_map_key(state.totals, ref), do: state

  defp measure_saved(ref, stack, state) do
    with false <- ref in stack && {:error, "runs itself"},
         {:ok, spec} <- saved(ref, state) do
      {total, state} = measure(spec, [ref | stack], state)
      %{state | specs: Map.put(state.specs, ref, spec), totals: Map.put(state.totals, ref, total)}
    else
      {:error, reason} ->
        %{
          state
          | problems: ["the saved program #{ref} #{reason}" | state.problems],
            totals: Map.put(state.totals, ref, zero())
        }
    end
  end

  defp saved(ref, %{host: host, context: context}) do
    if function_exported?(host, :program, 2) do
      case host.program(ref, context) do
        {:ok, %Spec{} = spec} -> {:ok, spec}
        {:ok, document} -> parse(document)
        {:error, reason} -> {:error, "was not found: #{inspect(reason)}"}
      end
    else
      {:error, "cannot be read: the host supplies none (program/2)"}
    end
  end

  defp parse(document) do
    with {:error, problems} <- Spec.parse(document) do
      {:error, "is not valid: " <> Enum.map_join(problems, "; ", &"#{&1.path} #{&1.message}")}
    end
  end

  defp check_callback(problems, _host, _name, _arity, 0, _lacks), do: problems

  defp check_callback(problems, host, name, arity, _count, lacks) do
    if function_exported?(host, name, arity),
      do: problems,
      else: ["the host #{lacks} (#{name}/#{arity})" | problems]
  end

  defp check_tools(problems, tools, allowed) when is_list(allowed) do
    allowed = MapSet.new(allowed, &to_string/1)

    case Enum.reject(tools, &MapSet.member?(allowed, &1)) do
      [] -> problems
      outside -> ["tools outside the allowed set: #{Enum.join(outside, ", ")}" | problems]
    end
  end

  defp check_budget(problems, key, worst, options, label) do
    case Keyword.get(options, key, 0) do
      limit when is_integer(limit) and worst <= limit ->
        problems

      limit when is_integer(limit) ->
        ["up to #{worst} #{label}; the budget allows #{limit}" | problems]

      other ->
        raise ArgumentError, "#{inspect(key)} must be a whole number, got: #{inspect(other)}"
    end
  end

  # The program and every saved one it runs, whose references are named by its `ref`.
  defp check_types(spec, actions, saved) do
    inside =
      Enum.map(Enum.sort_by(saved, &elem(&1, 0)), fn {ref, child} ->
        child
        |> Types.check(actions, saved)
        |> Map.new(fn {ruling, found} -> {ruling, Enum.map(found, &"#{ref}: #{&1}")} end)
      end)

    Enum.reduce([Types.check(spec, actions, saved) | inside], fn child, all ->
      Map.merge(all, child, fn _ruling, a, b -> a ++ b end)
    end)
  end

  # Before `:actions` is given a program runs as it did, whatever its declared inputs say.
  defp check_types_fit(problems, _types, false), do: problems
  defp check_types_fit(problems, types, true), do: Enum.reverse(types.refused, problems)

  defp zero,
    do: %{tool: 0, ask: 0, decide: 0, program: 0, tools: MapSet.new(), tables: MapSet.new()}

  defp count(steps, factor, saved),
    do:
      Enum.reduce(steps, zero(), &merge(&2, count_step(&1, factor, saved), fn x, y -> x + y end))

  defp count_step(%Step{kind: :tool, tool: tool}, factor, _saved),
    do: %{zero() | tool: factor, tools: MapSet.new([tool])}

  defp count_step(%Step{kind: :ask}, factor, _saved), do: %{zero() | ask: factor}

  defp count_step(%Step{kind: :decide, table: table}, factor, _saved),
    do: %{zero() | decide: factor, tables: MapSet.new([table])}

  defp count_step(%Step{kind: :program, ref: ref}, factor, saved) do
    # One that runs itself has no total yet, and is refused.
    total = Map.get(saved, ref, zero())

    %{
      total
      | tool: total.tool * factor,
        ask: total.ask * factor,
        decide: total.decide * factor,
        program: (total.program + 1) * factor
    }
  end

  defp count_step(%Step{kind: :map} = step, factor, saved),
    do: count(step.steps, factor * step.max, saved)

  defp count_step(%Step{kind: :switch} = step, factor, saved) do
    step
    |> bodies()
    |> Enum.map(&count(&1, factor, saved))
    |> Enum.reduce(zero(), &merge(&1, &2, fn x, y -> max(x, y) end))
  end

  defp count_step(%Step{}, _factor, _saved), do: zero()

  defp merge(a, b, numbers) do
    Map.merge(a, b, fn
      key, x, y when key in [:tools, :tables] -> MapSet.union(x, y)
      _count, x, y -> numbers.(x, y)
    end)
  end

  defp refs(steps) do
    Enum.flat_map(steps, fn
      %Step{kind: :program, ref: ref} -> [ref]
      step -> step |> bodies() |> Enum.flat_map(&refs/1)
    end)
    |> Enum.uniq()
  end

  defp bodies(%Step{kind: :map} = step), do: [step.steps]

  defp bodies(%Step{kind: :switch} = step),
    do: Enum.map(step.cases ++ List.wrap(step.default), &body_steps/1)

  defp bodies(%Step{}), do: []

  defp body_steps(%{body: body}), do: body.steps
  defp body_steps(%{steps: steps}), do: steps
end

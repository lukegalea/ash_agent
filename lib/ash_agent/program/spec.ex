# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Spec do
  @moduledoc """
  A tool program as validated data: what a model writes (JSON) once it has been
  checked, its FEEL expressions parsed and its names resolved.

  `parse/1` takes the decoded JSON (string keys) and returns either a spec or every
  problem found, each with the path to the offending value
  (`"steps[2].args.path"`), so a model can correct its program in one turn.

  ## The document

      {
        "inputs": {"prefix": {"type": "string"}},
        "steps": [
          {"id": "files", "kind": "tool", "tool": "list_files", "args": {"prefix": "prefix"}},
          {"id": "notes", "kind": "map", "over": "files.paths", "as": "path", "max": 50,
           "steps": [{"id": "body", "kind": "tool", "tool": "read_file", "args": {"path": "path"}}]},
          {"id": "long", "kind": "filter", "over": "notes", "where": "string length(item.content) > 1000"},
          {"kind": "return", "value": "for n in long return n.path"}
        ]
      }

  Every string in `args`, `inputs`, `over`, `where`, `expr`, `on`, `when` and `value`
  is a FEEL expression; to pass a literal string, quote it in FEEL (`"\\"lib/\\""`).
  JSON numbers, booleans, `null`, arrays and objects in `args` and `inputs` are
  literals.

  ## Step kinds

    * `tool`: call a tool (`tool`, `args`). The host dispatches it
      (`c:AshAgent.Program.Host.call_tool/3`).
    * `map`: run `steps` once per element of `over`, bound to `as` (default `item`);
      `max` (required) bounds the list, `concurrency` (default 4) the batch run at
      once. The result is the list of each element's `emit` step (default: the last).
    * `filter`: the elements of `over` for which `where` holds, the element bound to
      `as` (default `item`).
    * `reduce` and `collect` (the same): the value of `expr`.
    * `switch`: the first case whose `when` holds runs its `steps`; otherwise
      `default`. The result is the chosen body's `emit` step (default: the last), or
      `null` when nothing ran.
    * `decide`: evaluate a published decision table (`table`, `inputs`) through the
      host (`c:AshAgent.Program.Host.decide/3`).
    * `ask`: a tool-free model call (`prompt`, optional `value`) through the host
      (`c:AshAgent.Program.Host.ask/3`). The only step that uses a model.
    * `program`: run a saved program (`ref`, `inputs`), which the host supplies
      (`c:AshAgent.Program.Host.program/2`). It is checked and counted with this one.
    * `return`: the program's result (`value`); last, at the top level, at most once.
      Without one the result is the last top-level step's.
    * `delegate` is reserved for child runs (decision D6) and refused until they land.

  Step ids match `^[a-z][a-z0-9_]{0,39}$`, are unique in the whole program, have no
  `__`, and are not FEEL keywords. A step sees the program's inputs, the steps before
  it at its own level and at every enclosing level, and the `as` names of the maps
  around it. A body's steps are not visible outside it: use the map or switch's id.
  """

  alias AshAgent.Program.Feel

  @max_steps 200
  @max_map 10_000
  @max_concurrency 16
  @kinds ~w(tool map filter reduce collect switch decide ask program return delegate)
  @input_types ~w(string number integer boolean list object any)
  @reserved ~w(true false null and or not for in return if then else some every satisfies between instance of function item)

  defmodule Step do
    @moduledoc "One validated step of a tool program."
    defstruct [
      :id,
      :kind,
      :path,
      :tool,
      :over,
      :as,
      :max,
      :concurrency,
      :emit,
      :where,
      :expr,
      :table,
      :prompt,
      :value,
      :ref,
      :default,
      args: %{},
      inputs: %{},
      steps: [],
      cases: [],
      deps: nil
    ]

    @type value_source :: {:expr, AshAgent.Program.Feel.Expr.t()} | {:literal, term()}
    @type body :: %{steps: [t()], emit: String.t() | nil}
    @type t :: %__MODULE__{
            id: String.t() | nil,
            kind: atom(),
            path: String.t(),
            tool: String.t() | nil,
            args: %{String.t() => value_source()},
            inputs: %{String.t() => value_source()},
            over: AshAgent.Program.Feel.Expr.t() | nil,
            as: String.t() | nil,
            max: pos_integer() | nil,
            concurrency: pos_integer() | nil,
            steps: [t()],
            emit: String.t() | nil,
            where: AshAgent.Program.Feel.Expr.t() | nil,
            expr: AshAgent.Program.Feel.Expr.t() | nil,
            cases: [%{when: AshAgent.Program.Feel.Expr.t(), body: body()}],
            default: body() | nil,
            table: String.t() | nil,
            prompt: String.t() | nil,
            value: AshAgent.Program.Feel.Expr.t() | nil,
            ref: String.t() | nil,
            deps: MapSet.t(String.t())
          }
  end

  defstruct [:digest, :return, :document, inputs: [], steps: []]

  @type input :: %{name: String.t(), type: String.t(), required?: boolean()}
  @type t :: %__MODULE__{
          digest: String.t(),
          inputs: [input()],
          steps: [Step.t()],
          return: AshAgent.Program.Feel.Expr.t() | nil,
          document: map()
        }
  @type problem :: %{path: String.t(), message: String.t()}

  @doc "The step kinds a document may use."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc "The input types a document may declare."
  @spec input_types() :: [String.t()]
  def input_types, do: @input_types

  @doc """
  Validates a decoded program document. Returns the spec, or every problem found
  with the path to the value at fault.
  """
  @spec parse(map()) :: {:ok, t()} | {:error, [problem()]}
  def parse(document) when is_map(document) do
    document = stringify(document)

    {inputs, problems} = parse_inputs(Map.get(document, "inputs", %{}))
    input_names = MapSet.new(inputs, & &1.name)

    state = %{problems: problems, ids: MapSet.new(input_names), count: 0}

    {steps, return, state} =
      case Map.get(document, "steps") do
        list when is_list(list) and list != [] ->
          parse_top(list, input_names, state)

        _ ->
          {[], nil, add(state, "steps", "must be a non-empty list of steps")}
      end

    state =
      if state.count > @max_steps,
        do: add(state, "steps", "has #{state.count} steps; at most #{@max_steps} are allowed"),
        else: state

    case Enum.reverse(state.problems) do
      [] ->
        {:ok,
         %__MODULE__{
           digest: AshAgent.Digest.sha256_hex(document),
           inputs: inputs,
           steps: steps,
           return: return,
           document: document
         }}

      problems ->
        {:error, problems}
    end
  end

  def parse(_document), do: {:error, [%{path: "", message: "must be a JSON object"}]}

  @doc "The values of the spec's declared inputs, or every problem with `inputs`."
  @spec cast(t(), map()) :: {:ok, %{String.t() => term()}} | {:error, [String.t()]}
  def cast(%__MODULE__{inputs: declared}, inputs) when is_map(inputs) do
    inputs = Map.new(inputs, fn {key, value} -> {to_string(key), value} end)

    problems =
      Enum.flat_map(declared, fn %{name: name, type: type, required?: required?} ->
        case Map.fetch(inputs, name) do
          :error when required? -> ["#{name} is required"]
          :error -> []
          {:ok, value} -> if type?(type, value), do: [], else: ["#{name} must be a #{type}"]
        end
      end)

    if problems == [],
      do: {:ok, Map.new(declared, &{&1.name, Map.get(inputs, &1.name)})},
      else: {:error, problems}
  end

  defp type?("any", _), do: true
  defp type?(_, nil), do: true
  defp type?("string", value), do: is_binary(value)
  defp type?("number", value), do: is_number(value) or is_struct(value, Decimal)
  defp type?("integer", value), do: is_integer(value)
  defp type?("boolean", value), do: is_boolean(value)
  defp type?("list", value), do: is_list(value)
  defp type?("object", value), do: is_map(value)

  # Inputs.

  defp parse_inputs(inputs) when is_map(inputs) do
    inputs
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce({[], []}, fn {name, decl}, {acc, problems} ->
      path = "inputs.#{name}"

      cond do
        not valid_id?(name) ->
          {acc, [problem(path, "is not a valid name (#{id_rule()})") | problems]}

        not is_map(decl) ->
          {acc, [problem(path, "must be an object such as {\"type\": \"string\"}") | problems]}

        Map.get(decl, "type", "any") not in @input_types ->
          {acc,
           [
             problem(path <> ".type", "must be one of #{Enum.join(@input_types, ", ")}")
             | problems
           ]}

        true ->
          input = %{
            name: name,
            type: Map.get(decl, "type", "any"),
            required?: Map.get(decl, "required", true) != false
          }

          {[input | acc], problems}
      end
    end)
    |> then(fn {inputs, problems} -> {Enum.reverse(inputs), problems} end)
  end

  defp parse_inputs(_), do: {[], [problem("inputs", "must be an object of name to declaration")]}

  # Steps at the top level, where a final `return` may appear.

  defp parse_top(list, visible, state) do
    last = length(list) - 1

    {steps, return, _visible, state} =
      list
      |> Enum.with_index()
      |> Enum.reduce({[], nil, visible, state}, fn {raw, index},
                                                   {steps, return, visible, state} ->
        path = "steps[#{index}]"

        cond do
          return_step?(raw) and index != last ->
            {steps, return, visible, add(state, path, "a return must be the last step")}

          return_step?(raw) ->
            case expression(raw, "value", path, visible, state, required: true) do
              {nil, state} -> {steps, return, visible, state}
              {expr, state} -> {steps, expr, visible, state}
            end

          true ->
            {step, state} = parse_step(raw, path, visible, state)
            visible = if step && step.id, do: MapSet.put(visible, step.id), else: visible
            {if(step, do: [step | steps], else: steps), return, visible, state}
        end
      end)

    {Enum.reverse(steps), return, state}
  end

  defp return_step?(raw), do: is_map(raw) and Map.get(raw, "kind") == "return"

  # A body (map or switch case): no return; returns the steps, their emit and the
  # names they bind.
  defp parse_body(raw, path, visible, state) do
    case raw do
      list when is_list(list) and list != [] ->
        {steps, _visible, state} =
          list
          |> Enum.with_index()
          |> Enum.reduce({[], visible, state}, fn {raw, index}, {steps, visible, state} ->
            step_path = "#{path}[#{index}]"

            if return_step?(raw) do
              {steps, visible,
               add(state, step_path, "return is only allowed as the program's last step")}
            else
              {step, state} = parse_step(raw, step_path, visible, state)
              visible = if step && step.id, do: MapSet.put(visible, step.id), else: visible
              {if(step, do: [step | steps], else: steps), visible, state}
            end
          end)

        {Enum.reverse(steps), state}

      _ ->
        {[], add(state, path, "must be a non-empty list of steps")}
    end
  end

  defp parse_step(raw, path, _visible, state) when not is_map(raw),
    do: {nil, add(state, path, "must be an object")}

  defp parse_step(raw, path, visible, state) do
    state = %{state | count: state.count + 1}
    kind = Map.get(raw, "kind")
    {id, state} = step_id(raw, path, state)

    cond do
      kind == "delegate" ->
        {nil,
         add(
           state,
           path <> ".kind",
           "delegate is reserved for child runs (decision D6) and not available yet"
         )}

      kind not in @kinds ->
        {nil,
         add(
           state,
           path <> ".kind",
           "must be one of #{Enum.join(@kinds -- ["delegate", "return"], ", ")}"
         )}

      true ->
        step = %Step{
          id: id,
          kind: String.to_existing_atom(kind),
          path: path,
          deps: MapSet.new([])
        }

        {step, state} = parse_kind(step, raw, visible, state)
        {%{step | deps: MapSet.intersection(step.deps, visible)}, state}
    end
  end

  defp step_id(raw, path, state) do
    id = Map.get(raw, "id")

    cond do
      not is_binary(id) ->
        {nil, add(state, path <> ".id", "is required (#{id_rule()})")}

      not valid_id?(id) ->
        {nil, add(state, path <> ".id", "#{inspect(id)} is not valid (#{id_rule()})")}

      MapSet.member?(state.ids, id) ->
        {nil, add(state, path <> ".id", "#{inspect(id)} is already used by an input or a step")}

      true ->
        {id, %{state | ids: MapSet.put(state.ids, id)}}
    end
  end

  defp parse_kind(%Step{kind: :tool} = step, raw, visible, state) do
    state = require_string(raw, "tool", step.path, state)
    {args, deps, state} = values(raw, "args", step.path, visible, state)
    {%{step | tool: raw["tool"], args: args, deps: deps}, state}
  end

  defp parse_kind(%Step{kind: :map} = step, raw, visible, state) do
    {over, state} = expression(raw, "over", step.path, visible, state, required: true)
    {as, state} = binder(raw, step.path, visible, state)
    {max, state} = bounded_integer(raw, "max", step.path, @max_map, nil, state)

    {concurrency, state} =
      bounded_integer(raw, "concurrency", step.path, @max_concurrency, 4, state)

    inner = MapSet.put(visible, as)
    {steps, state} = parse_body(raw["steps"], step.path <> ".steps", inner, state)
    {emit, state} = emit(raw, step.path, steps, state)
    bound = MapSet.new([as | Enum.map(steps, & &1.id)])
    deps = MapSet.union(expr_deps(over), MapSet.difference(body_deps(steps), bound))

    {%{
       step
       | over: over,
         as: as,
         max: max,
         concurrency: concurrency,
         steps: steps,
         emit: emit,
         deps: deps
     }, state}
  end

  defp parse_kind(%Step{kind: :filter} = step, raw, visible, state) do
    {over, state} = expression(raw, "over", step.path, visible, state, required: true)
    {as, state} = binder(raw, step.path, visible, state)

    {where, state} =
      expression(raw, "where", step.path, MapSet.put(visible, as), state, required: true)

    deps = MapSet.union(expr_deps(over), MapSet.delete(expr_deps(where), as))
    {%{step | over: over, as: as, where: where, deps: deps}, state}
  end

  defp parse_kind(%Step{kind: kind} = step, raw, visible, state)
       when kind in [:reduce, :collect] do
    {expr, state} = expression(raw, "expr", step.path, visible, state, required: true)
    {%{step | expr: expr, deps: expr_deps(expr)}, state}
  end

  defp parse_kind(%Step{kind: :switch} = step, raw, visible, state) do
    {cases, state} =
      case raw["cases"] do
        list when is_list(list) and list != [] ->
          list
          |> Enum.with_index()
          |> Enum.reduce({[], state}, fn {case_raw, index}, {cases, state} ->
            path = "#{step.path}.cases[#{index}]"

            if is_map(case_raw) do
              {condition, state} =
                expression(case_raw, "when", path, visible, state, required: true)

              {steps, state} = parse_body(case_raw["steps"], path <> ".steps", visible, state)
              {emit, state} = emit(case_raw, path, steps, state)
              {[%{when: condition, body: %{steps: steps, emit: emit}} | cases], state}
            else
              {cases, add(state, path, "must be an object with when and steps")}
            end
          end)
          |> then(fn {cases, state} -> {Enum.reverse(cases), state} end)

        _ ->
          {[], add(state, step.path <> ".cases", "must be a non-empty list of cases")}
      end

    {default, state} =
      case raw["default"] do
        nil ->
          {nil, state}

        default when is_map(default) ->
          {steps, state} =
            parse_body(default["steps"], step.path <> ".default.steps", visible, state)

          {emit, state} = emit(default, step.path <> ".default", steps, state)
          {%{steps: steps, emit: emit}, state}

        _ ->
          {nil, add(state, step.path <> ".default", "must be an object with steps")}
      end

    bodies = Enum.map(cases, & &1.body) ++ List.wrap(default)

    deps =
      Enum.reduce(cases, MapSet.new([]), &MapSet.union(&2, expr_deps(&1.when)))
      |> MapSet.union(
        Enum.reduce(bodies, MapSet.new([]), fn body, acc ->
          bound = MapSet.new(body.steps, & &1.id)
          MapSet.union(acc, MapSet.difference(body_deps(body.steps), bound))
        end)
      )

    {%{step | cases: cases, default: default, deps: deps}, state}
  end

  defp parse_kind(%Step{kind: :decide} = step, raw, visible, state) do
    state = require_string(raw, "table", step.path, state)
    {inputs, deps, state} = values(raw, "inputs", step.path, visible, state)
    {%{step | table: raw["table"], inputs: inputs, deps: deps}, state}
  end

  defp parse_kind(%Step{kind: :ask} = step, raw, visible, state) do
    state = require_string(raw, "prompt", step.path, state)
    {value, state} = expression(raw, "value", step.path, visible, state, required: false)
    {%{step | prompt: raw["prompt"], value: value, deps: expr_deps(value)}, state}
  end

  defp parse_kind(%Step{kind: :program} = step, raw, visible, state) do
    state = require_string(raw, "ref", step.path, state)
    {inputs, deps, state} = values(raw, "inputs", step.path, visible, state)
    {%{step | ref: raw["ref"], inputs: inputs, deps: deps}, state}
  end

  # Helpers.

  defp body_deps(steps), do: Enum.reduce(steps, MapSet.new([]), &MapSet.union(&2, &1.deps))

  # Built through `Enum.into/2` so that dialyzer keeps the set opaque (a literal
  # `%MapSet{}` and `MapSet.union/2`'s inferred type expose its representation).
  defp expr_deps(nil), do: Enum.into([], MapSet.new([]))
  defp expr_deps(expr), do: Feel.names(expr)

  defp expression(raw, key, path, visible, state, required: required?) do
    case Map.get(raw, key) do
      nil when required? ->
        {nil, add(state, "#{path}.#{key}", "is required (a FEEL expression)")}

      nil ->
        {nil, state}

      source when is_binary(source) ->
        parse_expr(source, "#{path}.#{key}", visible, state)

      _ ->
        {nil, add(state, "#{path}.#{key}", "must be a FEEL expression (a string)")}
    end
  end

  defp parse_expr(source, path, visible, state) do
    case Feel.parse(source) do
      {:ok, expr} ->
        unknown = MapSet.difference(expr.refs, visible)

        if MapSet.size(unknown) == 0 do
          {%{
             expr
             | refs: MapSet.intersection(expr.refs, visible),
               lenient_refs: MapSet.intersection(expr.lenient_refs, visible)
           }, state}
        else
          names = unknown |> Enum.sort() |> Enum.join(", ")

          {nil,
           add(state, path, "names nothing in scope: #{names} (inputs, earlier steps, map names)")}
        end

      {:error, message} ->
        {nil, add(state, path, "is not valid FEEL: #{message}")}
    end
  end

  defp values(raw, key, path, visible, state) do
    case Map.get(raw, key, %{}) do
      map when is_map(map) ->
        Enum.reduce(Enum.sort_by(map, &elem(&1, 0)), {%{}, MapSet.new([]), state}, fn
          {name, source}, {acc, deps, state} when is_binary(source) ->
            case parse_expr(source, "#{path}.#{key}.#{name}", visible, state) do
              {nil, state} ->
                {acc, deps, state}

              {expr, state} ->
                {Map.put(acc, name, {:expr, expr}), MapSet.union(deps, Feel.names(expr)), state}
            end

          {name, literal}, {acc, deps, state} ->
            {Map.put(acc, name, {:literal, literal}), deps, state}
        end)

      _ ->
        {%{}, MapSet.new([]), add(state, "#{path}.#{key}", "must be an object of name to value")}
    end
  end

  defp binder(raw, path, visible, state) do
    as = Map.get(raw, "as", "item")

    cond do
      not is_binary(as) ->
        {"item", add(state, path <> ".as", "must be a name")}

      MapSet.member?(visible, as) ->
        {as,
         add(state, path <> ".as", "#{inspect(as)} is already a name in scope; choose another")}

      as == "item" or valid_id?(as) ->
        {as, state}

      true ->
        {"item", add(state, path <> ".as", "#{inspect(as)} is not valid (#{id_rule()})")}
    end
  end

  defp bounded_integer(raw, key, path, limit, default, state) do
    case Map.get(raw, key, default) do
      nil ->
        {nil, add(state, "#{path}.#{key}", "is required (an integer from 1 to #{limit})")}

      value when is_integer(value) and value >= 1 and value <= limit ->
        {value, state}

      _ ->
        {default, add(state, "#{path}.#{key}", "must be an integer from 1 to #{limit}")}
    end
  end

  defp emit(raw, path, steps, state) do
    ids = Enum.map(steps, & &1.id)

    case Map.get(raw, "emit") do
      nil ->
        {List.last(ids), state}

      emit when is_binary(emit) ->
        if emit in ids,
          do: {emit, state},
          else: {List.last(ids), add(state, path <> ".emit", "must name a step of this body")}

      _ ->
        {List.last(ids), add(state, path <> ".emit", "must name a step of this body")}
    end
  end

  defp require_string(raw, key, path, state) do
    case Map.get(raw, key) do
      value when is_binary(value) and value != "" -> state
      _ -> add(state, "#{path}.#{key}", "is required (a non-empty string)")
    end
  end

  defp valid_id?(name) when is_binary(name) do
    Regex.match?(~r/^[a-z][a-z0-9_]{0,39}$/, name) and not String.contains?(name, "__") and
      name not in @reserved
  end

  defp valid_id?(_), do: false

  defp id_rule,
    do: "lowercase, starts with a letter, letters, digits and _ only, no __, not a FEEL keyword"

  defp add(state, path, message),
    do: %{state | problems: [problem(path, message) | state.problems]}

  defp problem(path, message), do: %{path: path, message: message}

  defp stringify(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end

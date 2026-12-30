# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Types do
  @moduledoc """
  What a tool program's steps give each other, by the types their Ash actions already declare.

  The host names the action behind each tool (`:actions`, `%{"read_visit" => {MyApp.Visit,
  :read_visit}}`). A generic action's `returns` and `constraints` are the tool's output type;
  its arguments, accepted attributes and, for an update or destroy, primary key are the types
  of the tool's `args`. There is no other place to declare a type.

  ## Before the program runs

  Each value a step takes from another is one of three things:

    * **proved**: its declared type fits the argument's;
    * **refused**: it cannot fit. It is of another kind (a list for a string, a string for an
      integer), it reads a field the output does not declare, or it is one named type
      (`Ash.Type.NewType`) for another that is not its subtype, as a patient's id for a
      visit's. This is stricter than Ash's casting, which reads `"5"` as an integer;
    * **unverified**: nothing here proves or refuses it. The output is not declared (a read, a
      create, a decision, a model call, a switch, a tool with no action named), the
      expression computes something, or the argument's type is narrower than the output's (a
      string for a UUID). It is reported, never counted as a match.

  Kinds, fields and named types are compared. Constraints such as `max_length`, and whether a
  value may be nil, are not: the action checks those when it is called.

  ## While it runs

  A tool's answer is held to its action's declaration before any step reads it (`accept/4`):
  its declared type, constraints included, and then the action's `result_checks`
  (`AshAgent.ResultCheck`). That is how an action declares that an answer such as
  `{"ok": false}` is a failure: with a check that refuses it. An answer that is refused fails
  the step.
  """

  alias AshAgent.Effects
  alias AshAgent.Program.Feel
  alias AshAgent.Program.Spec
  alias AshAgent.Program.Spec.Step
  alias AshAgent.Run.ToolResult

  # `names` are the named types (`Ash.Type.NewType`) a type is, outermost first; `base` the
  # Ash type under them. `of` is a list's element type, `fields` an object's by name, or nil
  # when it declares none. `closed?` says that a field not named is one it does not have.
  @type type ::
          :unknown
          | %{
              kind: :string | :integer | :number | :boolean | :object | :list,
              base: module() | nil,
              names: [module()],
              of: type() | nil,
              fields: %{String.t() => %{type: type(), required?: boolean()}} | nil,
              closed?: boolean()
            }

  @type actions :: %{String.t() => %{resource: module(), action: struct()}}

  @kinds %{
    Ash.Type.String => :string,
    Ash.Type.CiString => :string,
    Ash.Type.Atom => :string,
    Ash.Type.UUID => :string,
    Ash.Type.UUIDv7 => :string,
    Ash.Type.Integer => :integer,
    Ash.Type.Decimal => :number,
    Ash.Type.Float => :number,
    Ash.Type.Boolean => :boolean,
    Ash.Type.Map => :object,
    Ash.Type.Struct => :object
  }

  # Types that take any value of their kind.
  @widest [nil, Ash.Type.String, Ash.Type.CiString, Ash.Type.Map, Ash.Type.Struct] ++
            [Ash.Type.Integer, Ash.Type.Decimal, Ash.Type.Float, Ash.Type.Boolean]

  @doc "The host's `:actions` option, resolved. Raises for one that names no action."
  @spec actions(keyword()) :: actions()
  def actions(options) do
    options
    |> Keyword.get(:actions, %{})
    |> Map.new(fn {tool, {resource, name}} ->
      action =
        Ash.Resource.Info.action(resource, name) ||
          raise ArgumentError,
                ":actions names #{inspect(resource)}.#{name} for #{tool}, which is no action"

      {to_string(tool), %{resource: resource, action: action}}
    end)
  end

  @doc "The tools of `tools` whose action declares no output type."
  @spec unknown_outputs([String.t()], actions()) :: [String.t()]
  def unknown_outputs(tools, actions), do: Enum.filter(tools, &(output(&1, actions) == :unknown))

  @doc """
  Every reference between the steps of `spec` that is refused, and every one that is
  unverified, each with its path. `saved` are the programs it runs, by `ref`.
  """
  @spec check(Spec.t(), actions(), %{String.t() => Spec.t()}) ::
          %{refused: [String.t()], unverified: [String.t()]}
  def check(%Spec{} = spec, actions, saved) do
    state = %{actions: actions, saved: saved, refused: [], unverified: []}
    scope = Map.new(spec.inputs, &{&1.name, input(&1)})
    {scope, state} = steps(spec.steps, scope, state)

    {_type, state} =
      if spec.return, do: infer(spec.return, scope, "return", state), else: {nil, state}

    %{refused: Enum.reverse(state.refused), unverified: Enum.reverse(state.unverified)}
  end

  # --- the walk ------------------------------------------------------------

  defp steps(steps, scope, state) do
    Enum.reduce(steps, {scope, state}, fn step, {scope, state} ->
      {type, state} = step(step, scope, state)
      {Map.put(scope, step.id, type), state}
    end)
  end

  defp step(%Step{kind: :tool} = step, scope, state) do
    takes = &argument(step.tool, &1, state.actions)
    state = values(step.args, takes, "#{step.path}.args", scope, state)
    {output(step.tool, state.actions), state}
  end

  defp step(%Step{kind: :program} = step, scope, state) do
    inputs =
      case Map.fetch(state.saved, step.ref) do
        {:ok, spec} -> Map.new(spec.inputs, &{&1.name, input(&1)})
        :error -> %{}
      end

    takes = &Map.get(inputs, &1, :unknown)
    {:unknown, values(step.inputs, takes, "#{step.path}.inputs", scope, state)}
  end

  defp step(%Step{kind: :decide} = step, scope, state),
    do: {:unknown, values(step.inputs, fn _ -> :unknown end, "#{step.path}.inputs", scope, state)}

  defp step(%Step{kind: :ask, value: nil}, _scope, state), do: {:unknown, state}

  defp step(%Step{kind: :ask} = step, scope, state) do
    {_type, state} = infer(step.value, scope, "#{step.path}.value", state)
    {:unknown, state}
  end

  defp step(%Step{kind: kind} = step, scope, state) when kind in [:reduce, :collect],
    do: infer(step.expr, scope, "#{step.path}.expr", state)

  defp step(%Step{kind: :filter} = step, scope, state), do: over(step, scope, state)

  defp step(%Step{kind: :map} = step, scope, state) do
    {source, state} = over(step, scope, state)
    {body, state} = steps(step.steps, Map.put(scope, step.as, element(source)), state)
    {list(Map.fetch!(body, step.emit)), state}
  end

  # Which body runs is not known, so neither is the type.
  defp step(%Step{kind: :switch} = step, scope, state) do
    bodies = Enum.map(step.cases, & &1.body) ++ List.wrap(step.default)
    state = Enum.reduce(bodies, state, fn body, acc -> elem(steps(body.steps, scope, acc), 1) end)
    {:unknown, state}
  end

  # What a map or a filter goes over: a list, or it is refused.
  defp over(step, scope, state) do
    path = "#{step.path}.over"
    {type, state} = infer(step.over, scope, path, state)
    {type, rule(fits(type, list(:unknown)), step.over.source, path, state, type == :unknown)}
  end

  defp values(sources, takes, path, scope, state) do
    sources
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(state, fn {name, source}, state ->
      path = "#{path}.#{name}"

      case source do
        # A literal is in the document to be read: only one that cannot fit is reported.
        {:literal, value} ->
          rule(fits(literal(value), takes.(name)), inspect(value, limit: 5), path, state, false)

        {:expr, expr} ->
          {type, state} = infer(expr, scope, path, state)
          reference? = MapSet.size(Feel.names(expr)) > 0
          rule(fits(type, takes.(name)), expr.source, path, state, reference?)
      end
    end)
  end

  defp rule(:ok, _source, _path, state, _report?), do: state
  defp rule({:unverified, _why}, _source, _path, state, false), do: state

  defp rule({:unverified, why}, source, path, state, true),
    do: %{state | unverified: ["#{path}: `#{source}` #{why}" | state.unverified]}

  defp rule({:refused, why}, source, path, state, _report?),
    do: %{state | refused: ["#{path}: `#{source}` #{why}" | state.refused]}

  # --- the type of an expression -------------------------------------------

  defp infer(expr, scope, path, state) do
    case type(expr.ast, scope) do
      {:refused, why} -> {:unknown, rule({:refused, why}, expr.source, path, state, true)}
      type -> {type, state}
    end
  end

  # Names, their fields, list filters, comprehensions, objects and literals have a type;
  # anything that computes is unknown.
  defp type({:identifier, name}, scope), do: Map.get(scope, name, :unknown)
  defp type({:literal, value}, _scope), do: literal(value)

  defp type({:path, base, field}, scope) do
    with %{} = type <- type(base, scope), do: field(type, field)
  end

  defp type({:filter, source, predicate}, scope) do
    with %{} = source <- type(source, scope) do
      case {source, predicate} do
        {%{kind: :list}, {:literal, %Decimal{}}} ->
          element(source)

        {%{kind: :list}, {:binary, op, _, _}} when op in ~w(eq neq lt lte gt gte and or)a ->
          source

        _index_or_condition ->
          :unknown
      end
    end
  end

  defp type({:for, name, source, body}, scope) when is_binary(name),
    do: type({:for, [{name, source}], body}, scope)

  defp type({:for, bindings, body}, scope) do
    bindings
    |> Enum.reduce_while(scope, fn {name, source}, scope ->
      case type(source, scope) do
        {:refused, why} -> {:halt, {:refused, why}}
        source -> {:cont, Map.put(scope, name, element(source))}
      end
    end)
    |> case do
      {:refused, why} -> {:refused, why}
      scope -> with type when not is_tuple(type) <- type(body, scope), do: list(type)
    end
  end

  defp type({:context, entries}, scope) do
    entries
    |> Enum.reduce_while({%{}, scope}, fn {name, value}, {fields, scope} ->
      case type(value, scope) do
        {:refused, why} ->
          {:halt, {:refused, why}}

        type ->
          field = %{type: type, required?: true}
          {:cont, {Map.put(fields, name, field), Map.put(scope, name, type)}}
      end
    end)
    |> case do
      {:refused, why} -> {:refused, why}
      {fields, _scope} -> %{basic(:object) | fields: fields}
    end
  end

  defp type(_computed, _scope), do: :unknown

  defp field(%{kind: :list, of: %{kind: kind} = item}, name) when kind != :list do
    with type when not is_tuple(type) <- field(item, name), do: list(type)
  end

  defp field(%{kind: :object, fields: fields} = object, name) do
    case fields do
      %{^name => %{type: type}} -> type
      %{} when object.closed? -> {:refused, "reads #{name}, which is not a declared field"}
      _undeclared -> :unknown
    end
  end

  defp field(%{kind: kind}, name) when kind != :list,
    do: {:refused, "reads #{name} of #{article(kind)}, which has no fields"}

  defp field(_list, _name), do: :unknown

  defp element(%{kind: :list, of: of}), do: of
  defp element(_type), do: :unknown

  defp literal(value) when is_binary(value), do: basic(:string)
  defp literal(value) when is_boolean(value), do: basic(:boolean)
  defp literal(value) when is_integer(value), do: basic(:integer)
  defp literal(value) when is_float(value), do: basic(:number)

  defp literal(%Decimal{} = value),
    do: basic(if(Decimal.integer?(value), do: :integer, else: :number))

  defp literal(value) when is_list(value), do: list(:unknown)
  defp literal(value) when is_map(value) and not is_struct(value), do: basic(:object)
  defp literal(_value), do: :unknown

  # --- whether one type fits another ---------------------------------------

  defp fits(:unknown, _takes), do: {:unverified, "has no declared type"}
  defp fits(_gives, :unknown), do: {:unverified, "goes where no type is declared"}

  defp fits(gives, takes) do
    with :ok <- kinds(gives.kind, takes.kind),
         do: worst([names(gives, takes), inside(gives, takes)])
  end

  defp kinds(kind, kind), do: :ok
  defp kinds(:integer, :number), do: :ok
  defp kinds(:number, :integer), do: {:unverified, "is a number, for an integer"}

  defp kinds(gives, takes),
    do: {:refused, "is #{article(gives)}, and #{article(takes)} is needed"}

  defp names(%{names: gives, base: from}, %{names: takes, base: to}) do
    cond do
      takes == [] and (to in @widest or to == from) -> :ok
      takes != [] and hd(takes) in gives -> :ok
      takes == [] or gives == [] -> {:unverified, "is not known to be #{name(takes, to)}"}
      hd(gives) in takes -> {:unverified, "is not known to be #{name(takes, to)}"}
      true -> {:refused, "is #{name(gives, from)}, and #{name(takes, to)} is needed"}
    end
  end

  defp inside(%{kind: :list, of: gives}, %{kind: :list, of: takes}) do
    # A list of anything is taken as it is.
    if takes == :unknown, do: :ok, else: fits(gives, takes)
  end

  defp inside(%{kind: :object} = gives, %{kind: :object, fields: %{} = takes}) do
    Enum.map(takes, fn {name, %{type: type, required?: required?}} ->
      case gives.fields do
        %{^name => %{type: given}} -> given |> fits(type) |> in_field(name)
        %{} when required? and gives.closed? -> {:refused, "lacks the field #{name}"}
        _undeclared when required? -> {:unverified, "is not known to have the field #{name}"}
        _optional -> :ok
      end
    end)
    |> worst()
  end

  defp inside(_gives, _takes), do: :ok

  defp in_field(:ok, _name), do: :ok
  defp in_field({ruling, why}, name), do: {ruling, "has a field #{name} that #{why}"}

  defp worst(rulings) do
    Enum.find(rulings, &match?({:refused, _}, &1)) ||
      Enum.find(rulings, :ok, &match?({:unverified, _}, &1))
  end

  defp name([name | _], _base), do: inspect(name)
  defp name([], base), do: inspect(base)

  defp article(:integer), do: "an integer"
  defp article(:object), do: "an object"
  defp article(kind), do: "a #{kind}"

  # --- declared types ------------------------------------------------------

  defp output(tool, actions) do
    case actions do
      %{^tool => %{action: %{type: :action, returns: returns} = action}} when returns != nil ->
        declared(returns, action.constraints)

      _nothing_declared ->
        :unknown
    end
  end

  defp argument(tool, name, actions) do
    with %{^tool => %{resource: resource, action: action}} <- actions,
         %{type: type, constraints: constraints} <- find_input(resource, action, name) do
      declared(type, constraints)
    else
      _nothing_declared -> :unknown
    end
  end

  defp find_input(resource, action, name) do
    key = if action.type in [:update, :destroy], do: Ash.Resource.Info.primary_key(resource)
    attributes = Map.get(action, :accept, []) ++ List.wrap(key)

    Enum.find(action.arguments, &(to_string(&1.name) == name)) ||
      Enum.find_value(attributes, fn attribute ->
        to_string(attribute) == name && Ash.Resource.Info.attribute(resource, attribute)
      end)
  end

  defp input(%{type: "any"}), do: :unknown
  defp input(%{type: "list"}), do: list(:unknown)

  defp input(%{type: type}) when type in ~w(string number integer boolean object),
    do: basic(String.to_existing_atom(type))

  defp basic(kind),
    do: %{kind: kind, base: nil, names: [], of: nil, fields: nil, closed?: false}

  defp list(of), do: %{basic(:list) | of: of}

  # `within` are the named types around this one: a type that holds itself has no end, so inside
  # itself it is not compared.
  defp declared(type, constraints, within \\ []) do
    {base, names, constraints} = unwrap(type, constraints || [], [])
    recursive? = Enum.any?(names, &(&1 in within))
    within = names ++ within

    case base do
      _base when recursive? ->
        :unknown

      {:array, item} ->
        %{list(declared(item, constraints[:items], within)) | names: names}

      base when is_map_key(@kinds, base) ->
        fields = if @kinds[base] == :object, do: declared_fields(constraints[:fields], within)
        %{basic(@kinds[base]) | base: base, names: names, fields: fields, closed?: fields != nil}

      _not_compared ->
        :unknown
    end
  end

  # `Ash.Type.NewType.subtype_of/1` goes straight to the base; the names on the way say which
  # named type is a subtype of which.
  defp unwrap(type, constraints, names) do
    type = Ash.Type.get_type(type)

    if is_atom(type) and Ash.Type.NewType.new_type?(type) do
      constraints = Ash.Type.NewType.constraints(type, constraints)
      unwrap(type.subtype_of(), constraints, [type | names])
    else
      {type, Enum.reverse(names), constraints}
    end
  end

  defp declared_fields(nil, _within), do: nil

  defp declared_fields(fields, within) do
    Map.new(fields, fn {name, field} ->
      type = %{
        type: declared(field[:type], field[:constraints], within),
        required?: field[:allow_nil?] == false
      }

      {to_string(name), type}
    end)
  end

  # --- a tool's answer -----------------------------------------------------

  @doc """
  Holds `value`, what `tool` answered for `args`, to its action's declaration: `:ok`, or
  `{:error, reason}` with a reason that never quotes the value. A tool with no action named
  is held to nothing.
  """
  @spec accept(String.t(), map(), term(), actions()) :: :ok | {:error, String.t()}
  def accept(tool, args, value, actions) do
    case actions do
      %{^tool => %{resource: resource, action: action}} ->
        with :ok <- conforms(action, value), do: passes(tool, resource, action, args, value)

      _not_named ->
        :ok
    end
  end

  @doc """
  Whether calling `tool` again after an answer that was refused repeats nothing: its action is
  declared read-only or idempotent.
  """
  @spec repeatable?(String.t(), actions()) :: boolean()
  def repeatable?(tool, actions) do
    with %{^tool => %{resource: resource, action: action}} <- actions,
         %{} = effect <- Effects.Info.effect(resource, action) do
      effect.read_only? or effect.idempotent?
    else
      _undeclared -> false
    end
  end

  @doc """
  Whether a call of `tool` may change something, so its step claims its journal key: true
  unless the action `actions` names for it is declared read-only or idempotent, or `effects`
  names it `:read`.
  """
  @spec effectful?(String.t(), actions(), map()) :: boolean()
  def effectful?(tool, actions, effects),
    do: not repeatable?(tool, actions) and Map.get(effects, tool) != :read

  defp conforms(%{type: :action, returns: returns} = action, value) when returns != nil do
    if holds?(value, returns, action.constraints || [], action.allow_nil?),
      do: :ok,
      else: {:error, "the answer is not the type its action declares"}
  end

  defp conforms(_action, _value), do: :ok

  defp holds?(nil, _type, _constraints, allow_nil?), do: allow_nil? == true

  defp holds?(value, type, constraints, _allow_nil?) do
    {base, _names, inner} = unwrap(type, constraints || [], [])

    of_kind?(value, base) and parts?(value, base, inner) and
      casts?(value, base, type, constraints || [])
  end

  defp of_kind?(value, {:array, _item}), do: is_list(value)

  defp of_kind?(value, base) do
    case Map.get(@kinds, base) do
      :string -> is_binary(value) or is_struct(value, Ash.CiString) or word?(value)
      :integer -> is_integer(value)
      # A decimal is a string in JSON.
      :number -> is_number(value) or is_struct(value, Decimal) or is_binary(value)
      :boolean -> is_boolean(value)
      :object -> is_map(value)
      nil -> true
    end
  end

  defp word?(value), do: is_atom(value) and not is_boolean(value)

  defp parts?(value, {:array, item}, constraints),
    do: Enum.all?(value, &holds?(&1, item, constraints[:items], constraints[:nil_items?]))

  defp parts?(value, base, constraints) when base in [Ash.Type.Map, Ash.Type.Struct] do
    Enum.all?(constraints[:fields] || [], fn {name, field} ->
      value
      |> Map.get(name, Map.get(value, to_string(name)))
      |> holds?(field[:type], field[:constraints], Keyword.get(field, :allow_nil?, true))
    end)
  end

  defp parts?(_value, _base, _constraints), do: true

  # A struct's declaration names a module, which an answer that went through JSON is not of.
  defp casts?(_value, Ash.Type.Struct, _type, _constraints), do: true

  defp casts?(value, _base, type, constraints) do
    with {:ok, cast} <- Ash.Type.cast_input(type, value, constraints),
         {:ok, _value} <- Ash.Type.apply_constraints(type, cast, constraints) do
      true
    else
      _does_not -> false
    end
  rescue
    _cannot -> false
  end

  defp passes(tool, resource, action, args, value) do
    checks =
      case Effects.Info.effect(resource, action) do
        nil -> []
        effect -> effect.result_checks
      end

    call = %{
      tool: tool,
      target: AshAgent.Invocation.Target.name(resource, action.name),
      input: args
    }

    case ToolResult.checked(checks, readable(value), call) do
      :ok -> :ok
      {:withheld, check, reason} -> {:error, "the answer was refused by #{check}: #{reason}"}
    end
  end

  # As a run's model would read it: decoded when it is JSON text, plain data otherwise.
  defp readable(value) when is_binary(value), do: ToolResult.decode(value)
  defp readable(value), do: value |> Feel.to_feel() |> Feel.from_feel()
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Compiler do
  @moduledoc """
  Compiles a validated `AshAgent.Program.Spec` to a `Reactor`, through
  `Reactor.Builder`.

  * Every step is a module (`AshAgent.Program.Steps`, and `Reactor.Step.Map` for
    maps); no anonymous function appears anywhere in the result.
  * A step's arguments are the earlier results and inputs its expressions name,
    so independent steps run concurrently from the dependency graph.
  * Inside a map, a step declares only the names bound at its own level (the
    element and earlier body steps); names from outside the map reach it as the
    map's extra arguments, which `Reactor.Step.Map` forwards to every body step.
  * A switch's bodies compile to their own sub-Reactors, run by
    `AshAgent.Program.Steps.Branch`.
  * `Reactor.Middleware.Telemetry` is attached, so every step reports
    `[:reactor, :step, …]` events inside the run's trace.

  Argument and step names come from a fixed pool of atoms (`:s0`, `:s1`, …) that
  is the same for every program, so model-written ids never create atoms. The
  compiled program carries the table from those names back to the spec's ids.
  """

  alias AshAgent.Program.Spec
  alias AshAgent.Program.Spec.Step
  alias AshAgent.Program.Steps
  alias Reactor.{Argument, Builder}

  # Steps (200), map sources (200), map names (200), inputs (100), the return.
  @pool_size 701
  @pool Enum.map(0..(@pool_size - 1), &:"s#{&1}")

  defmodule Compiled do
    @moduledoc "A compiled program: its Reactor and the table from atom names to the spec's."
    @enforce_keys [:reactor, :names, :inputs, :digest]
    defstruct [:reactor, :names, :inputs, :digest]

    @type t :: %__MODULE__{
            reactor: Reactor.t(),
            names: %{atom() => String.t()},
            inputs: %{String.t() => atom()},
            digest: String.t()
          }
  end

  @doc "Compiles `spec`. Fails only if the spec is too large for the name pool."
  @spec compile(Spec.t()) :: {:ok, Compiled.t()} | {:error, term()}
  def compile(%Spec{} = spec) do
    with {:ok, table} <- name_table(spec) do
      slots = table.slots
      level = MapSet.new(Enum.map(spec.inputs, & &1.name) ++ Enum.map(spec.steps, & &1.id))

      reactor =
        Enum.reduce(spec.inputs, Builder.new(), fn input, reactor ->
          Builder.add_input!(reactor, Map.fetch!(slots, {:name, input.name}))
        end)

      inputs = Map.new(spec.inputs, &{&1.name, Map.fetch!(slots, {:name, &1.name})})

      env = for {{:name, name}, slot} <- slots, into: %{}, do: {name, slot}

      with {:ok, reactor} <- add_steps(reactor, spec.steps, level, inputs, nil, env, slots),
           {:ok, reactor} <- add_return(reactor, spec, level, inputs, env, slots),
           {:ok, reactor} <- Builder.ensure_middleware(reactor, Reactor.Middleware.Telemetry) do
        {:ok,
         %Compiled{
           reactor: reactor,
           names: table.names,
           inputs: inputs,
           digest: spec.digest
         }}
      end
    end
  end

  @doc "The compiled program's Reactor inputs for `values` (`AshAgent.Program.Spec.cast/2`)."
  @spec bind(Compiled.t(), %{String.t() => term()}) :: %{atom() => term()}
  def bind(%Compiled{inputs: slots}, values),
    do: Map.new(values, fn {name, value} -> {Map.fetch!(slots, name), value} end)

  # Names. Each input, step id and map name gets a pool atom; a map's source
  # step and the return step get their own.
  defp name_table(spec) do
    entries =
      Enum.map(spec.inputs, &{{:name, &1.name}, &1.name}) ++
        Enum.flat_map(spec.steps, &step_entries/1) ++ [{:return, "return"}]

    if length(entries) > @pool_size do
      {:error, "the program needs #{length(entries)} names; at most #{@pool_size} are available"}
    else
      {slots, names} =
        entries
        |> Enum.zip(@pool)
        |> Enum.reduce({%{}, %{}}, fn {{key, name}, atom}, {slots, names} ->
          {Map.put(slots, key, atom), Map.put(names, atom, name)}
        end)

      {:ok, %{slots: slots, names: names}}
    end
  end

  defp step_entries(%Step{kind: :map} = step) do
    [
      {{:name, step.id}, step.id},
      {{:source, step.id}, step.id <> ".over"},
      {{:var, step.id}, step.as}
    ] ++
      Enum.flat_map(step.steps, &step_entries/1)
  end

  defp step_entries(%Step{kind: :switch} = step) do
    bodies = Enum.map(step.cases, & &1.body) ++ List.wrap(step.default)

    [
      {{:name, step.id}, step.id}
      | Enum.flat_map(bodies, fn body -> Enum.flat_map(body.steps, &step_entries/1) end)
    ]
  end

  defp step_entries(%Step{} = step), do: [{{:name, step.id}, step.id}]

  # Steps of one level. `level` is the set of names bound at this level; `inputs`
  # maps the names that are Reactor inputs here; `map` is the enclosing map step
  # (its id and element name) when the level is a map body.
  defp add_steps(reactor, steps, level, inputs, map, env, slots) do
    Enum.reduce_while(steps, {:ok, reactor}, fn step, {:ok, reactor} ->
      case add_step(reactor, step, level, inputs, map, env, slots) do
        {:ok, reactor} -> {:cont, {:ok, reactor}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # A map inside another map's body: `Steps.Each` over a compiled body.
  defp add_step(reactor, %Step{kind: :map} = step, level, inputs, map, env, slots)
       when map != nil do
    source = Map.fetch!(slots, {:source, step.id})
    var = Map.fetch!(slots, {:var, step.id})
    body = %{steps: step.steps, emit: step.emit}

    with {:ok, reactor} <-
           Builder.add_step(
             reactor,
             source,
             {Steps.Source, expr: step.over, max: step.max},
             arguments(feel_deps(step.over), level, inputs, map, env),
             max_retries: 0
           ),
         {:ok, compiled} <- compile_body(body, Map.put(env, step.as, var), slots) do
      Builder.add_step(
        reactor,
        name(step, slots),
        {Steps.Each, body: compiled, var: var, concurrency: step.concurrency},
        [Argument.from_result(:source, source) | arguments(step.deps, level, inputs, map, env)],
        max_retries: 0
      )
    end
  end

  defp add_step(reactor, %Step{kind: :map} = step, level, inputs, map, env, slots) do
    source = Map.fetch!(slots, {:source, step.id})
    var = Map.fetch!(slots, {:var, step.id})
    body_env = Map.put(env, step.as, var)
    body_level = MapSet.new([step.as | Enum.map(step.steps, & &1.id)])
    body_map = %{as: step.as, var: var, name: name(step, slots)}

    with {:ok, reactor} <-
           Builder.add_step(
             reactor,
             source,
             {Steps.Source, expr: step.over, max: step.max},
             arguments(feel_deps(step.over), level, inputs, map, env),
             max_retries: 0
           ),
         {:ok, body} <-
           add_steps(Builder.new(), step.steps, body_level, %{}, body_map, body_env, slots) do
      options = [
        state: :init,
        steps: body.steps,
        return: Map.fetch!(slots, {:name, step.emit}),
        batch_size: step.concurrency,
        strict_ordering?: true,
        allow_async?: true
      ]

      Builder.add_step(
        reactor,
        name(step, slots),
        {Reactor.Step.Map, options},
        [Argument.from_result(:source, source) | arguments(step.deps, level, inputs, map, env)],
        max_retries: 0,
        ref: :step_name
      )
    end
  end

  defp add_step(reactor, %Step{kind: :switch} = step, level, inputs, map, env, slots) do
    bodies =
      Enum.map(step.cases, fn %{when: condition, body: body} -> {condition, body} end)

    with {:ok, cases} <- compile_bodies(bodies, env, slots),
         {:ok, default} <- compile_default(step.default, env, slots) do
      options = [cases: cases, default: default]

      Builder.add_step(
        reactor,
        name(step, slots),
        {Steps.Branch, options},
        arguments(step.deps, level, inputs, map, env),
        max_retries: 0
      )
    end
  end

  defp add_step(reactor, %Step{} = step, level, inputs, map, env, slots) do
    Builder.add_step(
      reactor,
      name(step, slots),
      implementation(step),
      arguments(step.deps, level, inputs, map, env),
      max_retries: 0
    )
  end

  defp implementation(%Step{kind: :tool} = step),
    do: {Steps.Tool, tool: step.tool, args: step.args}

  defp implementation(%Step{kind: kind} = step) when kind in [:reduce, :collect],
    do: {Steps.Value, expr: step.expr}

  defp implementation(%Step{kind: :filter} = step),
    do: {Steps.Filter, over: step.over, where: step.where, as: step.as}

  defp implementation(%Step{kind: :decide} = step),
    do: {Steps.Decide, table: step.table, inputs: step.inputs}

  defp implementation(%Step{kind: :ask} = step),
    do: {Steps.Ask, prompt: step.prompt, value: step.value}

  defp implementation(%Step{kind: :program} = step),
    do: {Steps.CallProgram, ref: step.ref, inputs: step.inputs}

  # A switch body: its own Reactor whose inputs are the names it reads from
  # outside, returning its emit step.
  defp compile_bodies(bodies, env, slots) do
    Enum.reduce_while(bodies, {:ok, []}, fn {condition, body}, {:ok, acc} ->
      case compile_body(body, env, slots) do
        {:ok, compiled} -> {:cont, {:ok, [{condition, compiled} | acc]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn
      {:ok, cases} -> {:ok, Enum.reverse(cases)}
      error -> error
    end)
  end

  defp compile_default(nil, _env, _slots), do: {:ok, nil}
  defp compile_default(body, env, slots), do: compile_body(body, env, slots)

  defp compile_body(%{steps: steps, emit: emit}, env, slots) do
    bound = MapSet.new(steps, & &1.id)

    reads =
      steps
      |> Enum.reduce(MapSet.new([]), &MapSet.union(&2, &1.deps))
      |> MapSet.difference(bound)

    input_slots = Enum.map(reads, &Map.fetch!(env, &1))
    inputs = Map.new(reads, &{&1, Map.fetch!(env, &1)})

    reactor = Enum.reduce(input_slots, Builder.new(), &Builder.add_input!(&2, &1))

    with {:ok, reactor} <-
           add_steps(
             reactor,
             steps,
             MapSet.union(bound, MapSet.new(reads)),
             inputs,
             nil,
             env,
             slots
           ),
         {:ok, reactor} <- Builder.return(reactor, Map.fetch!(slots, {:name, emit})),
         {:ok, reactor} <- Builder.ensure_middleware(reactor, Reactor.Middleware.Telemetry) do
      {:ok, %{reactor: reactor, inputs: input_slots}}
    end
  end

  defp add_return(reactor, %Spec{return: nil, steps: steps}, _level, _inputs, _env, slots) do
    last = Map.fetch!(slots, {:name, List.last(steps).id})

    case unread_maps(reactor, steps, slots) -- [last] do
      [] ->
        Builder.return(reactor, last)

      unread ->
        slot = Map.fetch!(slots, :return)
        arguments = Enum.map([last | unread], &Argument.from_result(&1, &1))

        with {:ok, reactor} <-
               Builder.add_step(reactor, slot, {Steps.Result, of: last}, arguments,
                 max_retries: 0
               ) do
          Builder.return(reactor, slot)
        end
    end
  end

  defp add_return(reactor, %Spec{return: expr, steps: steps}, level, inputs, env, slots) do
    slot = Map.fetch!(slots, :return)
    read = arguments(feel_deps(expr), level, inputs, nil, env)
    names = Enum.map(read, & &1.name)

    unread =
      for map <- unread_maps(reactor, steps, slots), map not in names do
        Argument.from_result(map, map)
      end

    with {:ok, reactor} <-
           Builder.add_step(
             reactor,
             slot,
             {Steps.Value, expr: expr},
             read ++ unread,
             max_retries: 0
           ) do
      Builder.return(reactor, slot)
    end
  end

  # The program's maps whose result no step reads. The return waits for them:
  # Reactor's async executor drops the result of a step nothing depends on, and
  # `Reactor.Step.Map` reads its own to go on to its next batch, so a map nothing
  # read failed the program (`MissingResultError`, reactor 1.0.8). Only the top
  # level runs async: a switch's bodies and a nested map's run synchronously.
  defp unread_maps(reactor, steps, slots) do
    read =
      for step <- reactor.steps,
          %{source: %Reactor.Template.Result{name: name}} <- step.arguments,
          into: MapSet.new(),
          do: name

    for %Step{kind: :map} = step <- steps,
        slot = name(step, slots),
        not MapSet.member?(read, slot),
        do: slot
  end

  # The arguments for the names a step reads: those bound at this level, as a
  # Reactor input, the enclosing map's element, or an earlier result. Names bound
  # further out arrive as the enclosing map's extra arguments.
  defp arguments(names, level, inputs, map, env) do
    names
    |> Enum.filter(&MapSet.member?(level, &1))
    |> Enum.sort()
    |> Enum.map(fn name ->
      cond do
        Map.has_key?(inputs, name) ->
          Argument.from_input(Map.fetch!(inputs, name), Map.fetch!(inputs, name))

        map != nil and name == map.as ->
          Argument.from_element(map.var, map.name)

        true ->
          slot = Map.fetch!(env, name)
          Argument.from_result(slot, slot)
      end
    end)
  end

  defp feel_deps(nil), do: MapSet.new([])
  defp feel_deps(expr), do: AshAgent.Program.Feel.names(expr)

  defp name(%Step{id: id}, slots), do: Map.fetch!(slots, {:name, id})
end

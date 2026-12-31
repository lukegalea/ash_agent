# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Steps do
  @moduledoc """
  The Reactor steps a tool program compiles to. Every one is a module: a compiled
  program holds no anonymous function, so it can be inspected, rendered and
  re-run from its data (AE ADR 0004: inline steps are content-hashed functions that
  a deploy renames).

    * `Value`: a FEEL expression (reduce, collect, return).
    * `Result`: an earlier step's result, as it is.
    * `Source`: a map's list, checked against the map's `max`.
    * `Filter`: the elements for which a FEEL predicate holds.
    * `Tool`, `Decide`, `Ask`: effects, through the host
      (`AshAgent.Program.Host`) and the journal (`AshAgent.Program.Journal`).
    * `Branch`: a switch; it runs the chosen body's compiled sub-Reactor.
    * `CallProgram`: a saved program, as it was checked with the program that runs it.

  `Reactor.Step.Map` runs map bodies.
  """

  alias AshAgent.Program.{Feel, Journal}

  @doc false
  # The FEEL context a step sees: its arguments, by program name.
  def feel_context(arguments, context) do
    names = program(context).names

    Enum.reduce(arguments, %{}, fn {slot, value}, acc ->
      case Map.fetch(names, slot) do
        {:ok, name} -> Map.put(acc, name, value)
        :error -> acc
      end
    end)
  end

  @doc false
  def program(context), do: Map.fetch!(context, :ash_agent_program)

  @doc false
  # The step's path in the program, such as "notes[3].body".
  def path(context) do
    program = program(context)
    program.prefix <> render(context.current_step.name, program.names)
  end

  defp render({Reactor.Step.Map, map, step, index}, names),
    do: "#{render(map, names)}[#{index}].#{render(step, names)}"

  defp render(slot, names), do: Map.get(names, slot, inspect(slot))

  @doc false
  def evaluate(%Feel.Expr{} = expr, scope), do: Feel.evaluate(expr, scope)

  @doc false
  # Evaluates a map of value sources (FEEL expressions or literals).
  def evaluate_values(sources, scope) do
    Enum.reduce_while(sources, {:ok, %{}}, fn
      {name, {:literal, value}}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, name, value)}}

      {name, {:expr, expr}}, {:ok, acc} ->
        case Feel.evaluate(expr, scope) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, name, value)}}
          {:error, message} -> {:halt, {:error, "#{name}: #{message}"}}
        end
    end)
  end

  @started_without_result "started in an earlier run of this program and left no recorded result; it was not run again"

  @doc false
  def started_without_result, do: @started_without_result

  @doc false
  # Runs `fun` unless the journal already holds this step's result for this request. `keep?` says whether a
  # result is recorded. An effectful step claims its key first, and a claim it left is never run again unless
  # the host answers for it.
  def journaled(context, request, fun, keep? \\ fn _result -> true end, effectful? \\ false) do
    program = program(context)
    path = path(context)
    key = {program.invocation_id, program.digest, path, digest(request)}

    case Journal.fetch(program.journal, key) do
      {:ok, result} ->
        replay(program, path, result)

      :error ->
        start(program, key, path, fun, keep?, effectful?)
    end
  end

  defp replay(program, path, result) do
    :telemetry.execute([:ash_agent, :program, :replay], %{count: 1}, %{
      program_digest: program.digest,
      path: path
    })

    {:ok, result}
  end

  defp start(program, key, path, fun, keep?, effectful?) do
    call = %{
      host_context: program.host_context,
      invocation_id: program.invocation_id,
      program_digest: program.digest,
      path: path
    }

    claim = if effectful?, do: Journal.claim(program.journal, key), else: :new

    case claim do
      :new ->
        act(program, key, fun.(program.host, call), keep?)

      :restarted ->
        # The first driver may have recorded the result between this run's read and its claim.
        case Journal.fetch(program.journal, key) do
          {:ok, result} ->
            replay(program, path, result)

          :error ->
            :telemetry.execute([:ash_agent, :program, :outcome_unknown], %{count: 1}, %{
              program_digest: program.digest,
              path: path,
              invocation_id: program.invocation_id
            })

            recover(program, key, fun, call, keep?)
        end
    end
  end

  defp act(program, key, {:ok, result}, keep?) do
    if keep?.(result),
      do: :ok = Journal.put(program.journal, key, result),
      else: :ok = Journal.release(program.journal, key)

    {:ok, result}
  end

  defp act(program, key, {:error, reason}, _keep?) do
    :ok = Journal.release(program.journal, key)
    {:error, reason}
  end

  defp recover(program, key, fun, call, keep?) do
    if function_exported?(program.host, :recover, 1) do
      case program.host.recover(call) do
        {:ok, result} -> act(program, key, {:ok, result}, keep?)
        :run -> act(program, key, fun.(program.host, call), keep?)
        {:error, reason} -> {:error, reason}
      end
    else
      # The Tool step adds the step's path (`wrap/2`).
      {:error, started_without_result()}
    end
  end

  defp digest(request) do
    AshAgent.Digest.sha256_hex(request)
  rescue
    ArgumentError ->
      :crypto.hash(:sha256, :erlang.term_to_binary(request)) |> Base.encode16(case: :lower)
  end

  @doc false
  # Runs a compiled Reactor inside the step `context` is of, as `program`.
  def run_inside(reactor, inputs, program, context) do
    sub_context = %{
      ash_agent_program: program,
      telemetry_metadata: Map.get(context, :telemetry_metadata, %{})
    }

    case Reactor.run(reactor, inputs, sub_context, async?: false) do
      {:ok, value} -> {:ok, value}
      {:error, errors} -> {:error, errors}
      other -> error(context, "it did not finish: #{inspect(other, limit: 5)}")
    end
  end

  @doc false
  def error(context, message), do: {:error, "#{path(context)}: #{message}"}
end

defmodule AshAgent.Program.Steps.Value do
  @moduledoc "A FEEL expression over the step's arguments."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    case Steps.evaluate(options[:expr], Steps.feel_context(arguments, context)) do
      {:ok, value} -> {:ok, value}
      {:error, message} -> Steps.error(context, message)
    end
  end
end

defmodule AshAgent.Program.Steps.Result do
  @moduledoc "The result of the step named by `of`, unchanged."
  use Reactor.Step

  @impl true
  def run(arguments, _context, options), do: {:ok, Map.fetch!(arguments, options[:of])}
end

defmodule AshAgent.Program.Steps.Source do
  @moduledoc "A map's list: a FEEL expression that must give a list of at most `max` elements."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    max = options[:max]

    case Steps.evaluate(options[:expr], Steps.feel_context(arguments, context)) do
      {:ok, list} when is_list(list) ->
        if length(list) <= max,
          do: {:ok, list},
          else:
            Steps.error(context, "the list has #{length(list)} elements; the map allows #{max}")

      {:ok, nil} ->
        {:ok, []}

      {:ok, other} ->
        Steps.error(context, "over must give a list, got #{inspect(other, limit: 5)}")

      {:error, message} ->
        Steps.error(context, message)
    end
  end
end

defmodule AshAgent.Program.Steps.Filter do
  @moduledoc "The elements of a list for which a FEEL predicate holds."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    scope = Steps.feel_context(arguments, context)

    with {:ok, list} <- Steps.evaluate(options[:over], scope),
         true <- is_list(list) || {:error, "over must give a list"} do
      Enum.reduce_while(list, {:ok, []}, fn element, {:ok, kept} ->
        case Steps.evaluate(options[:where], Map.put(scope, options[:as], element)) do
          {:ok, true} -> {:cont, {:ok, [element | kept]}}
          {:ok, _} -> {:cont, {:ok, kept}}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)
      |> case do
        {:ok, kept} -> {:ok, Enum.reverse(kept)}
        {:error, message} -> Steps.error(context, message)
      end
    else
      {:error, message} -> Steps.error(context, message)
    end
  end
end

defmodule AshAgent.Program.Steps.Tool do
  @moduledoc """
  A tool call through the host, journaled, whose answer is held to what the tool's action
  declares (`AshAgent.Program.Types.accept/4`). A refused answer fails the step. It is journaled
  all the same unless the action is declared read-only or idempotent, so running the program
  again never repeats an effect because of what it answered; a replayed answer is held to the
  declaration again. It claims its key before it calls when its tool may change something,
  so a run that died mid-call does not repeat the effect.
  """
  use Reactor.Step
  alias AshAgent.Program.{Steps, Types}

  @impl true
  def run(arguments, context, options) do
    with {:ok, args} <-
           Steps.evaluate_values(options[:args], Steps.feel_context(arguments, context)) do
      program = Steps.program(context)
      tool = options[:tool]
      actions = program.actions
      accept = &Types.accept(tool, args, &1, actions)
      keep? = &(not Types.repeatable?(tool, actions) or accept.(&1) == :ok)
      call_tool = fn host, call -> host.call_tool(tool, args, call) end
      request = %{"tool" => tool, "args" => args}

      with {:ok, answer} <-
             Steps.journaled(
               context,
               request,
               call_tool,
               keep?,
               Types.effectful?(tool, actions, program.effects)
             ),
           :ok <- accept.(answer),
           do: {:ok, answer}
    end
    |> wrap(context)
  end

  defp wrap({:ok, value}, _context), do: {:ok, value}
  defp wrap({:error, reason}, context) when is_binary(reason), do: Steps.error(context, reason)
  defp wrap({:error, reason}, context), do: Steps.error(context, inspect(reason))
end

defmodule AshAgent.Program.Steps.Decide do
  @moduledoc "A decision table evaluated through the host, journaled."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    table = options[:table]

    with {:ok, inputs} <-
           Steps.evaluate_values(options[:inputs], Steps.feel_context(arguments, context)),
         {:ok, value} <-
           Steps.journaled(context, %{"table" => table, "inputs" => inputs}, fn host, call ->
             host.decide(table, inputs, call)
           end) do
      {:ok, value}
    else
      {:error, reason} ->
        Steps.error(context, if(is_binary(reason), do: reason, else: inspect(reason)))
    end
  end
end

defmodule AshAgent.Program.Steps.Ask do
  @moduledoc "A tool-free model call through the host, journaled."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    prompt = options[:prompt]

    with {:ok, value} <- value(options[:value], arguments, context),
         {:ok, answer} <-
           Steps.journaled(context, %{"prompt" => prompt, "value" => value}, fn host, call ->
             host.ask(prompt, value, call)
           end) do
      {:ok, answer}
    else
      {:error, reason} ->
        Steps.error(context, if(is_binary(reason), do: reason, else: inspect(reason)))
    end
  end

  defp value(nil, _arguments, _context), do: {:ok, nil}

  defp value(expr, arguments, context),
    do: Steps.evaluate(expr, Steps.feel_context(arguments, context))
end

defmodule AshAgent.Program.Steps.CallProgram do
  @moduledoc """
  A saved program, run as it was resolved and checked before anything started. Its steps
  use the same host, journal and invocation; their paths start with this step's
  (`"north.notes[3].body"`), and each is journaled on its own, so a crash inside it resumes
  there.
  """
  use Reactor.Step
  alias AshAgent.Program.{Compiler, Spec, Steps}

  @impl true
  def run(arguments, context, options) do
    program = Steps.program(context)
    %{spec: spec, compiled: compiled} = Map.fetch!(program.programs, options[:ref])

    with {:ok, inputs} <-
           Steps.evaluate_values(options[:inputs], Steps.feel_context(arguments, context)),
         {:ok, inputs} <- cast(spec, inputs) do
      inside = %{
        program
        | digest: spec.digest,
          names: compiled.names,
          prefix: Steps.path(context) <> "."
      }

      # In a process of its own: every program names its steps from the same pool, and
      # `Reactor.Middleware.Telemetry` keeps a step's start time in its process by name.
      fn ->
        Steps.run_inside(compiled.reactor, Compiler.bind(compiled, inputs), inside, context)
      end
      |> Task.async()
      |> Task.await(:infinity)
    else
      {:error, message} -> Steps.error(context, message)
    end
  end

  defp cast(spec, inputs) do
    with {:error, problems} <- Spec.cast(spec, inputs), do: {:error, Enum.join(problems, "; ")}
  end
end

defmodule AshAgent.Program.Steps.Branch do
  @moduledoc """
  A switch: the first case whose condition holds runs its body, a compiled
  sub-Reactor, with the same host, journal and telemetry; its path is prefixed
  with the switch's (`"route.cases[1].…"`).
  """
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    scope = Steps.feel_context(arguments, context)

    chosen =
      options[:cases]
      |> Enum.with_index()
      |> Enum.reduce_while(:none, fn {{condition, body}, index}, :none ->
        case Steps.evaluate(condition, scope) do
          {:ok, true} -> {:halt, {:ok, body, "cases[#{index}]"}}
          {:ok, _} -> {:cont, :none}
          {:error, message} -> {:halt, {:error, message}}
        end
      end)

    chosen =
      case {chosen, options[:default]} do
        {:none, nil} -> :none
        {:none, body} -> {:ok, body, "default"}
        other -> elem(other, 0)
      end

    case chosen do
      :none -> {:ok, nil}
      {:error, message} -> Steps.error(context, message)
      {:ok, body, label} -> run_body(body, label, arguments, context)
    end
  end

  defp run_body(%{reactor: reactor, inputs: input_slots}, label, arguments, context) do
    program = Steps.program(context)
    inputs = Map.take(arguments, input_slots)
    program = %{program | prefix: Steps.path(context) <> "." <> label <> "."}

    Steps.run_inside(reactor, inputs, program, context)
  end
end

defmodule AshAgent.Program.Steps.Each do
  @moduledoc """
  A map nested inside another map's body. `Reactor.Step.Map` renames a nested
  map per element but leaves its children's element references on the original
  name, so a nested map instead runs its body (a compiled sub-Reactor) once per
  element, `concurrency` at a time; each element's paths read
  `"outer[0].inner[2].step"`.
  """
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    %{reactor: reactor, inputs: input_slots} = options[:body]
    {list, arguments} = Map.pop(arguments, :source)
    program = Steps.program(context)
    path = Steps.path(context)
    shared = Map.take(arguments, input_slots)

    list
    |> Enum.with_index()
    |> Task.async_stream(
      fn {element, index} ->
        inputs = Map.put(shared, options[:var], element)
        Steps.run_inside(reactor, inputs, %{program | prefix: "#{path}[#{index}]."}, context)
      end,
      max_concurrency: options[:concurrency],
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce_while({:ok, []}, fn
      {:ok, {:ok, value}}, {:ok, acc} ->
        {:cont, {:ok, [value | acc]}}

      {:ok, {:error, errors}}, _ ->
        {:halt, {:error, errors}}

      {:exit, reason}, _ ->
        {:halt, Steps.error(context, "an element exited: #{inspect(reason, limit: 5)}")}
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end
end

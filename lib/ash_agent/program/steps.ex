# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Steps do
  @moduledoc """
  The Reactor steps a tool program compiles to. Every one is a module: a compiled
  program holds no anonymous function, so it can be inspected, rendered and
  re-run from its data (AE ADR 0004: inline steps are content-hashed functions that
  a deploy renames).

    * `Value`: a FEEL expression (reduce, collect, return).
    * `Source`: a map's list, checked against the map's `max`.
    * `Filter`: the elements for which a FEEL predicate holds.
    * `Tool`, `Decide`, `Ask`, `CallProgram`: effects, through the host
      (`AshAgent.Program.Host`) and the journal (`AshAgent.Program.Journal`).
    * `Branch`: a switch; it runs the chosen body's compiled sub-Reactor.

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

  @doc false
  # Runs `fun` unless the journal already holds this step's result for this request.
  def journaled(context, request, fun) do
    program = program(context)
    path = path(context)
    key = {program.digest, path, digest(request)}

    case Journal.fetch(program.journal, key) do
      {:ok, result} ->
        :telemetry.execute([:ash_agent, :program, :replay], %{count: 1}, %{
          program_digest: program.digest,
          path: path
        })

        {:ok, result}

      :error ->
        call = %{host_context: program.host_context, program_digest: program.digest, path: path}

        with {:ok, result} <- fun.(program.host, call) do
          :ok = Journal.put(program.journal, key, result)
          {:ok, result}
        end
    end
  end

  defp digest(request) do
    AshAgent.Digest.sha256_hex(request)
  rescue
    ArgumentError ->
      :crypto.hash(:sha256, :erlang.term_to_binary(request)) |> Base.encode16(case: :lower)
  end

  @doc false
  def optional(host, callback, arity) do
    Code.ensure_loaded?(host) and function_exported?(host, callback, arity)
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
  @moduledoc "A tool call through the host, journaled."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    with {:ok, args} <-
           Steps.evaluate_values(options[:args], Steps.feel_context(arguments, context)) do
      tool = options[:tool]

      Steps.journaled(context, %{"tool" => tool, "args" => args}, fn host, call ->
        host.call_tool(tool, args, call)
      end)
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
    host = Steps.program(context).host

    if Steps.optional(host, :decide, 3) do
      with {:ok, inputs} <-
             Steps.evaluate_values(options[:inputs], Steps.feel_context(arguments, context)),
           {:ok, value} <-
             Steps.journaled(context, %{"table" => options[:table], "inputs" => inputs}, fn host,
                                                                                            call ->
               host.decide(options[:table], inputs, call)
             end) do
        {:ok, value}
      else
        {:error, reason} ->
          Steps.error(context, if(is_binary(reason), do: reason, else: inspect(reason)))
      end
    else
      Steps.error(context, "the host evaluates no decision tables (decide/3)")
    end
  end
end

defmodule AshAgent.Program.Steps.Ask do
  @moduledoc "A tool-free model call through the host, journaled."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    host = Steps.program(context).host

    if Steps.optional(host, :ask, 3) do
      value_result =
        case options[:value] do
          nil -> {:ok, nil}
          expr -> Steps.evaluate(expr, Steps.feel_context(arguments, context))
        end

      with {:ok, value} <- value_result,
           {:ok, answer} <-
             Steps.journaled(context, %{"prompt" => options[:prompt], "value" => value}, fn host,
                                                                                            call ->
               host.ask(options[:prompt], value, call)
             end) do
        {:ok, answer}
      else
        {:error, reason} ->
          Steps.error(context, if(is_binary(reason), do: reason, else: inspect(reason)))
      end
    else
      Steps.error(context, "the host offers no model calls (ask/3)")
    end
  end
end

defmodule AshAgent.Program.Steps.CallProgram do
  @moduledoc "A saved program run through the host, journaled."
  use Reactor.Step
  alias AshAgent.Program.Steps

  @impl true
  def run(arguments, context, options) do
    host = Steps.program(context).host

    if Steps.optional(host, :run_program, 3) do
      with {:ok, inputs} <-
             Steps.evaluate_values(options[:inputs], Steps.feel_context(arguments, context)),
           {:ok, value} <-
             Steps.journaled(context, %{"program" => options[:ref], "inputs" => inputs}, fn host,
                                                                                            call ->
               host.run_program(options[:ref], inputs, call)
             end) do
        {:ok, value}
      else
        {:error, reason} ->
          Steps.error(context, if(is_binary(reason), do: reason, else: inspect(reason)))
      end
    else
      Steps.error(context, "the host runs no saved programs (run_program/3)")
    end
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

    sub_context = %{
      ash_agent_program: program,
      telemetry_metadata: Map.get(context, :telemetry_metadata, %{})
    }

    case Reactor.run(reactor, inputs, sub_context, async?: false) do
      {:ok, value} -> {:ok, value}
      {:error, errors} -> {:error, errors}
      other -> Steps.error(context, "the body did not finish: #{inspect(other, limit: 5)}")
    end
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
        sub_context = %{
          ash_agent_program: %{program | prefix: "#{path}[#{index}]."},
          telemetry_metadata: Map.get(context, :telemetry_metadata, %{})
        }

        inputs = Map.put(shared, options[:var], element)
        Reactor.run(reactor, inputs, sub_context, async?: false)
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

      {:ok, other}, _ ->
        {:halt, Steps.error(context, "an element did not finish: #{inspect(other, limit: 5)}")}

      {:exit, reason}, _ ->
        {:halt, Steps.error(context, "an element exited: #{inspect(reason, limit: 5)}")}
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end
end

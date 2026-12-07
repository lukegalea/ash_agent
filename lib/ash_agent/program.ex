# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program do
  @moduledoc """
  Tool programs: deterministic multi-tool workflows a model writes once, as data,
  and the system runs without a model.

  "List the open visits, read each one's notes, keep those over a thousand
  characters, and give me their ids" should not cost a model turn per call. The
  model writes the flow as a small JSON document (`AshAgent.Program.Spec`); the
  package checks it, compiles it to a `Reactor` and runs it:

      {:ok, spec} = AshAgent.Program.parse(document)
      verdict = AshAgent.Program.preflight(spec, tools: toolset, effects: effects, max_tool_calls: 200)
      {:ok, result} = AshAgent.Program.run(spec, %{"clinic" => "north"}, host: MyClinic.ProgramHost)

  * **Data, not code.** The glue between steps is FEEL (`AshAgent.Program.Feel`),
    pure and total, so there is nothing to sandbox.
  * **Checked whole, before it runs** (`AshAgent.Program.Preflight`): every tool in
    the run's toolset, the combined effects, the worst-case fan-out against a
    budget. The host rules once on the whole program (`c:AshAgent.Program.Host.gate/2`).
  * **Module-backed Reactor steps only** (`AshAgent.Program.Compiler`), concurrent
    where independent, each reported through `Reactor.Middleware.Telemetry`.
  * **Replayable** (`AshAgent.Program.Journal`): an effectful step whose key is
    recorded returns its result instead of acting again, so a program that crashed
    resumes by being run again.
  * **Reviewable**: `to_mermaid/2` draws the compiled graph.

  A program offers sequence, a branch, a map with a bound, calls of the run's own
  governed tools, FEEL glue, whole-program pre-flight and a replay journal. It does
  not offer a decision table, a model call or a call of another program: this
  package leaves those out rather than guessing what a host would mean by them.

  A run lasts one request: seconds to minutes. A program that must wait on a
  person or a timer is a host concern (enqueue a job that runs it again, and the
  journal replays what finished).
  """

  alias AshAgent.Program.{Compiler, Preflight, Spec}

  defmodule Result do
    @moduledoc "What a program run returns: its value, its digest and the verdict it ran under."
    defstruct [:value, :digest, :verdict]

    @type t :: %__MODULE__{
            value: term(),
            digest: String.t(),
            verdict: AshAgent.Program.Preflight.Verdict.t()
          }
  end

  @type document :: map()
  @type error ::
          {:invalid, [Spec.problem()]}
          | {:refused, Preflight.Verdict.t(), term()}
          | {:inputs, [String.t()]}
          | {:failed, term()}

  @doc "Validates a program document (`AshAgent.Program.Spec.parse/1`)."
  @spec parse(document()) :: {:ok, Spec.t()} | {:error, [Spec.problem()]}
  defdelegate parse(document), to: Spec

  @doc "Checks a whole program before it runs (`AshAgent.Program.Preflight.check/2`)."
  @spec preflight(Spec.t(), keyword()) :: Preflight.Verdict.t()
  defdelegate preflight(spec, options \\ []), to: Preflight, as: :check

  @doc "Compiles a program to a Reactor (`AshAgent.Program.Compiler.compile/1`)."
  @spec compile(Spec.t()) :: {:ok, Compiler.Compiled.t()} | {:error, term()}
  defdelegate compile(spec), to: Compiler

  @doc "The JSON Schema of a program document (`AshAgent.Program.Schema`)."
  @spec json_schema() :: map()
  defdelegate json_schema, to: AshAgent.Program.Schema, as: :schema

  @doc """
  Validates, checks, gates, compiles and runs a program.

  `inputs` has the program's input names as string keys. Options:

    * `:host` (required): the module implementing `AshAgent.Program.Host`.
    * `:host_context`: passed to every host callback and to `gate/2`.
    * `:journal`: `{module, state}` implementing `AshAgent.Program.Journal`.
    * `:toolset`: an `AshAgent.Run.Toolset.t/0`; a tool step's arguments are read
      by `AshAgent.Run.Toolset.request_args/2`, the same reading an ordinary tool
      call gets, and a tool outside it is refused. Without one, a step's arguments
      must already be a JSON object (the host's `call_tool/3` then owns their
      reading).
    * `:lineage`: the run, step, tool call and invocation the program is running
      under, as `AshAgent.Lineage` reads them. Every host call carries it, so a
      step's effect is attributed exactly like an ordinary call.
    * `:tools`, `:effects`, `:max_tool_calls`: pre-flight
      (`AshAgent.Program.Preflight.check/2`).
    * `:max_concurrency`, `:timeout`: passed to `Reactor.run/4`.
  """
  @spec run(Spec.t() | document(), map(), keyword()) :: {:ok, Result.t()} | {:error, error()}
  def run(spec_or_document, inputs, options) do
    host = Keyword.fetch!(options, :host)

    with {:ok, spec} <- ensure_spec(spec_or_document),
         verdict = Preflight.check(spec, options),
         :ok <- allowed(verdict, host, Keyword.get(options, :host_context)),
         {:ok, reactor_inputs} <- cast_inputs(spec, inputs),
         {:ok, compiled} <- compile_or_fail(spec) do
      context = %{
        ash_agent_program: %{
          host: host,
          host_context: Keyword.get(options, :host_context),
          journal: Keyword.get(options, :journal),
          digest: spec.digest,
          names: compiled.names,
          prefix: "",
          toolset: Keyword.get(options, :toolset),
          lineage: Keyword.get(options, :lineage) || %{}
        },
        telemetry_metadata: %{ash_agent_program: spec.digest}
      }

      run_options = Keyword.take(options, [:max_concurrency, :timeout])

      reactor_inputs =
        Map.new(reactor_inputs, fn {name, value} -> {Map.fetch!(compiled.inputs, name), value} end)

      case Reactor.run(compiled.reactor, reactor_inputs, context, run_options) do
        {:ok, value} -> {:ok, %Result{value: value, digest: spec.digest, verdict: verdict}}
        {:error, errors} -> {:error, {:failed, errors}}
        other -> {:error, {:failed, other}}
      end
    end
  end

  @doc "The compiled program's graph, as Mermaid."
  @spec to_mermaid(Spec.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def to_mermaid(%Spec{} = spec, options \\ []) do
    with {:ok, compiled} <- Compiler.compile(spec),
         {:ok, iodata} <- Reactor.Mermaid.to_mermaid(compiled.reactor, options) do
      {:ok, IO.iodata_to_binary(iodata)}
    end
  end

  defp ensure_spec(%Spec{} = spec), do: {:ok, spec}

  defp ensure_spec(document) when is_map(document) do
    case Spec.parse(document) do
      {:ok, spec} -> {:ok, spec}
      {:error, problems} -> {:error, {:invalid, problems}}
    end
  end

  defp allowed(%Preflight.Verdict{ok?: false} = verdict, _host, _context),
    do: {:error, {:refused, verdict, verdict.problems}}

  defp allowed(verdict, host, context) do
    if Code.ensure_loaded?(host) and function_exported?(host, :gate, 2) do
      try do
        case host.gate(verdict, context) do
          :allow -> :ok
          other -> {:error, {:refused, verdict, other}}
        end
      rescue
        exception -> {:error, {:refused, verdict, {:gate_failed, Exception.message(exception)}}}
      catch
        kind, reason ->
          {:error, {:refused, verdict, {:gate_failed, "#{kind}: #{inspect(reason)}"}}}
      end
    else
      :ok
    end
  end

  defp compile_or_fail(spec) do
    case Compiler.compile(spec) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, reason} -> {:error, {:failed, reason}}
    end
  end

  defp cast_inputs(%Spec{inputs: declared}, inputs) when is_map(inputs) do
    inputs = Map.new(inputs, fn {key, value} -> {to_string(key), value} end)

    problems =
      Enum.flat_map(declared, fn %{name: name, type: type, required?: required?} ->
        case Map.fetch(inputs, name) do
          :error when required? -> ["#{name} is required"]
          :error -> []
          {:ok, value} -> if type?(type, value), do: [], else: ["#{name} must be a #{type}"]
        end
      end)

    if problems == [] do
      {:ok, Map.new(declared, &{&1.name, Map.get(inputs, &1.name)})}
    else
      {:error, {:inputs, problems}}
    end
  end

  defp type?("any", _), do: true
  defp type?(_, nil), do: true
  defp type?("string", value), do: is_binary(value)
  defp type?("number", value), do: is_number(value) or is_struct(value, Decimal)
  defp type?("integer", value), do: is_integer(value)
  defp type?("boolean", value), do: is_boolean(value)
  defp type?("list", value), do: is_list(value)
  defp type?("object", value), do: is_map(value)
end

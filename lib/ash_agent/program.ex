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
      options = [host: MyClinic.ProgramHost, tools: toolset, effects: effects, max_tool_calls: 200]
      verdict = AshAgent.Program.preflight(spec, options)

      {:ok, result} =
        AshAgent.Program.run(spec, %{"clinic" => "north"}, [invocation_id: invocation.id] ++ options)

  * **Data, not code.** The glue between steps is FEEL (`AshAgent.Program.Feel`),
    pure and total, so there is nothing to sandbox.
  * **Checked whole, before it runs** (`AshAgent.Program.Preflight`): every tool in
    the run's toolset, the combined effects, the worst-case fan-out against a
    budget, with every saved program it runs read and counted in. The host then rules once
    on the whole program (`c:AshAgent.Program.Host.gate/2`). What the caller does not allow
    is refused: with no toolset and no budget, a program may call nothing.
  * **Typed by its actions** (`AshAgent.Program.Types`): with `:actions`, a step that cannot take
    what an earlier one gives is refused before anything runs, and what is not declared is
    reported as unknown.
  * **Module-backed Reactor steps only** (`AshAgent.Program.Compiler`), concurrent
    where independent, each reported through `Reactor.Middleware.Telemetry`.
  * **Replayable** (`AshAgent.Program.Journal`): an effectful step recorded for the same
    invocation returns its result instead of acting again, so a program that crashed
    resumes by being run again. A step that would change something claims its key before it
    acts, and one that an earlier run started without recording a result is not run again
    unless the host answers for it (`AshAgent.Program.Host.recover/1`).
  * **Reviewable**: `to_mermaid/2` draws the compiled graph.

  A run lasts one request: seconds to minutes. A program that must wait on a
  person or a timer is a host concern (enqueue a job that runs it again, and the
  journal replays what finished).
  """

  alias AshAgent.Program.{Compiler, Preflight, Spec, Types}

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
  defdelegate preflight(spec, options), to: Preflight, as: :check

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
    * `:invocation_id` (required): the invocation the program runs for. Running it again for
      the same one resumes it.
    * `:journal`: `{module, state}` implementing `AshAgent.Program.Journal`. Without one,
      nothing is replayed.
    * `:actions`: tool name to the `{resource, action}` it runs. A program whose steps do not
      fit those actions' declared types is refused, and a tool's answer is held to its
      action's declaration (`AshAgent.Program.Types`). The host then returns the action's
      value from `call_tool/3`, not a summary of it.
    * `:tools`, `:effects`, `:max_tool_calls`, `:max_asks`, `:max_decisions`,
      `:max_programs`: pre-flight (`AshAgent.Program.Preflight.check/2`).
    * `:max_concurrency`, `:timeout`: passed to `Reactor.run/4`.
  """
  @spec run(Spec.t() | document(), map(), keyword()) :: {:ok, Result.t()} | {:error, error()}
  def run(spec_or_document, inputs, options) do
    host = Keyword.fetch!(options, :host)
    invocation_id = Keyword.fetch!(options, :invocation_id)

    if not is_binary(invocation_id),
      do: raise(ArgumentError, ":invocation_id must be a string, got: #{inspect(invocation_id)}")

    with {:ok, spec} <- ensure_spec(spec_or_document),
         {:ok, inputs} <- cast(spec, inputs),
         {verdict, saved} = Preflight.resolve(spec, options),
         :ok <- allowed(verdict, host, Keyword.get(options, :host_context)),
         {:ok, compiled} <- compile_or_fail(spec),
         {:ok, programs} <- compile_saved(saved) do
      context = %{
        ash_agent_program: %{
          host: host,
          host_context: Keyword.get(options, :host_context),
          invocation_id: invocation_id,
          journal: Keyword.get(options, :journal),
          actions: Types.actions(options),
          effects: Keyword.get(options, :effects, %{}),
          programs: programs,
          digest: spec.digest,
          names: compiled.names,
          prefix: ""
        },
        telemetry_metadata: %{ash_agent_program: spec.digest}
      }

      run_options = Keyword.take(options, [:max_concurrency, :timeout])

      case Reactor.run(compiled.reactor, Compiler.bind(compiled, inputs), context, run_options) do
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
    case host.gate(verdict, context) do
      :allow -> :ok
      other -> {:error, {:refused, verdict, other}}
    end
  end

  defp compile_or_fail(spec) do
    case Compiler.compile(spec) do
      {:ok, compiled} -> {:ok, compiled}
      {:error, reason} -> {:error, {:failed, reason}}
    end
  end

  defp compile_saved(specs) do
    Enum.reduce_while(specs, {:ok, %{}}, fn {ref, spec}, {:ok, programs} ->
      case compile_or_fail(spec) do
        {:ok, compiled} ->
          {:cont, {:ok, Map.put(programs, ref, %{spec: spec, compiled: compiled})}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp cast(spec, inputs) do
    with {:error, problems} <- Spec.cast(spec, inputs), do: {:error, {:inputs, problems}}
  end
end

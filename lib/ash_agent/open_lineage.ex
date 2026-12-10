# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.OpenLineage do
  @moduledoc """
  The OpenLineage run events a run is reported as. Pure: it names an event and
  builds it, and never sends one; a host that wants the events names an emitter
  and this module hands each one to it. The package depends on no OpenLineage
  library.

  ## The events

  A run emits three events, from the writes that move it:

    * `START` when it is created (`start`, and any create of the run resource);
    * `COMPLETE` when it reaches `completed`, by `record_step` or `decide`;
    * `FAIL` when it reaches `failed` or `cancelled`, by any action that can end
      it (`claim_step`, `record_step`, `decide`, `request_cancel`).

  A step that claims nothing, a budget write, or an extended budget emits
  nothing. A run that is not live (`:eval`, `:shadow`) is a run like any other
  here: it is recorded, and its simulated tool calls are its effects.

  With no emitter configured nothing is built, nothing is emitted, and nothing
  fails. An emitter that raises is logged and does not change the run's write.

  ## The emitter

  The host names one in its configuration, as a module with `emit/1`, as
  `{module, function, args}` (the event is the last argument), or as a
  one-argument function:

      config :ash_agent, :open_lineage, MyClinic.Lineage
      # also
      config :ash_agent, :open_lineage, {MyClinic.Lineage, :emit, []}
      # also
      config :ash_agent, :open_lineage, &MyClinic.Lineage.emit/1

  The event is a map with string keys, ready for JSON encoding and for any
  OpenLineage client: `eventType`, `eventTime`, `producer`, `schemaURL`, `run`,
  `job`, `inputs`, `outputs`, and `errorMessage` on a `FAIL`. Names follow the
  OpenLineage specification at `schema_url/0`.

  ## Structural names only

  A run is the OpenLineage run (`run.runId` is the run's id). Its job is the
  agent (`job.name` is `agent_key`), and its namespace is `namespace/0`. Its
  datasets are the run's recorded effects: each invocation it requested, named
  by its target (`"Resource.Module.action"`, the name its declaration gives it)
  and split by the effects snapshot it was requested with: a `read_only` target
  is an input, anything else an output. An invocation that did not run
  (`rejected`, `stale`, `cancelled`, `failed`) names no dataset. An effect that
  succeeded, was handed on (`dispatched`), or may have happened
  (`outcome_unknown`) does.

  Nothing else is ever put in an event: not the input or the answer, not the
  instructions, not a tool call's arguments or result, not the executing
  principal, tenant or subject, and no data value of any kind. A value this
  module does not have is left out, never filled with a placeholder. The one
  extension is the host's run facets, below, which carry structural names too.

  ## Host run facets

  A host may add facets under `run.facets`, naming a provider with
  `config :ash_agent, :open_lineage_run_facets`: a module with `run_facets/1`,
  an `{module, function}` pair, or a one-argument function. It is called with
  the run for every event, and the map it answers is merged under
  `run.facets`; the package's `parent` facet wins a key clash. Facets carry
  structural names only — what the run is about, never its input, its answer
  or any data value. When no provider is set, when it raises or fails, or when
  it answers with anything but a map, the event goes out without host facets
  and the reason is logged: facets decorate an event, they never change a
  run's write.

  ## A delegated child run

  A run started by an invocation's target (`AshAgent.Invocation.Executor` hands
  it `context.ash_agent`) is a child of that invocation's run. Its `START`
  carries the OpenLineage parent facet: the parent invocation's `run_id` as the
  parent run, and that parent run's `agent_key` as the parent job — the same
  job name the parent run's own events carry, so one run never appears under
  two names. The lineage columns the invocation already records are the whole
  source; nothing is parsed out of a key, and a start outside an invocation has
  no parent and no facet.
  """

  require Logger

  @producer "https://github.com/lukegalea/ash_agent"
  @schema_url "https://openlineage.io/spec/2-0-2/OpenLineage.json"
  @parent_schema_url "https://openlineage.io/spec/facets/1-0-1/ParentRunFacet.json"
  @namespace "ash_agent"

  @dataset_statuses [:succeeded, :dispatched, :outcome_unknown]

  @typedoc "One OpenLineage run event, ready for JSON encoding."
  @type event :: %{required(String.t()) => term()}

  @typedoc "The parent of a child run: the run it belongs to and that run's job name."
  @type parent :: %{run_id: String.t(), job_name: String.t()}

  @typedoc "A host-configured sink: a module with `emit/1`, or a function or MFA that takes the event last."
  @type emitter :: module() | {module(), atom(), [term()]} | (event() -> any())

  @typedoc """
  A host-configured facets provider: a module with `run_facets/1`, an
  `{module, function}` pair, or a function that takes the run and answers a map.
  """
  @type facets_provider :: module() | {module(), atom()} | (Ash.Resource.record() -> map())

  @doc "The OpenLineage producer URL every event carries."
  @spec producer() :: String.t()
  def producer, do: @producer

  @doc "The OpenLineage specification every event's shape is taken from."
  @spec schema_url() :: String.t()
  def schema_url, do: @schema_url

  @doc "The job namespace every event carries: this package."
  @spec namespace() :: String.t()
  def namespace, do: @namespace

  @doc "Whether a host has configured an emitter."
  @spec configured?() :: boolean()
  def configured?, do: not is_nil(emitter())

  @doc "The host's configured emitter, or nil when it named none."
  @spec emitter() :: emitter() | nil
  def emitter, do: Application.get_env(:ash_agent, :open_lineage)

  @doc "The host's configured facets provider, or nil when it named none."
  @spec facets_provider() :: facets_provider() | nil
  def facets_provider, do: Application.get_env(:ash_agent, :open_lineage_run_facets)

  @doc """
  Hands `event` to the configured emitter. `:none` when no emitter is configured;
  `:ok` once it was called; `:error` when it raised (which is logged).
  """
  @spec emit(event()) :: :ok | :none | :error
  def emit(event) do
    case emitter() do
      nil -> :none
      {module, function, args} -> call(fn -> apply(module, function, args ++ [event]) end)
      fun when is_function(fun, 1) -> call(fn -> fun.(event) end)
      module when is_atom(module) -> call(fn -> module.emit(event) end)
      _misconfigured -> misconfigured()
    end
  end

  @doc """
  The host's facets for `run`, from `config :ash_agent, :open_lineage_run_facets`:
  a module with `run_facets/1`, an `{module, function}` pair, or a one-argument
  function. `%{}` when none is configured, when the provider raises or fails, or
  when it answers with anything but a map — each logged as a warning, never
  raised: facets decorate an event and never change a run's write.
  """
  @spec run_facets(Ash.Resource.record()) :: map()
  def run_facets(run) do
    case facets_provider() do
      nil -> %{}
      {module, function} -> host_facets(fn -> apply(module, function, [run]) end)
      fun when is_function(fun, 1) -> host_facets(fn -> fun.(run) end)
      module when is_atom(module) -> host_facets(fn -> module.run_facets(run) end)
      _misconfigured -> bad_provider()
    end
  end

  @doc "The `START` event for `run`."
  @spec start(Ash.Resource.record(), keyword()) :: event()
  def start(run, opts \\ []), do: event("START", run, opts)

  @doc "The `COMPLETE` event for `run`."
  @spec complete(Ash.Resource.record(), keyword()) :: event()
  def complete(run, opts \\ []), do: event("COMPLETE", run, opts)

  @doc "The `FAIL` event for `run`."
  @spec fail(Ash.Resource.record(), keyword()) :: event()
  def fail(run, opts \\ []), do: event("FAIL", run, opts)

  @doc """
  One event of `type`. `opts`: `:parent` (a `t:parent/0`), `:facets` (a map
  merged under `run.facets`, where the package's `parent` facet wins a key
  clash), `:inputs` and `:outputs` (dataset lists), `:error_message` (on a
  `FAIL`), and `:event_time`.
  """
  @spec event(String.t(), Ash.Resource.record(), keyword()) :: event()
  def event(type, run, opts \\ []) do
    event = %{
      "eventType" => type,
      "eventTime" => time(opts[:event_time]),
      "producer" => @producer,
      "schemaURL" => @schema_url,
      "run" => %{"runId" => to_string(run.id), "facets" => facets(opts[:facets], opts[:parent])},
      "job" => %{"namespace" => @namespace, "name" => run.agent_key, "facets" => %{}},
      "inputs" => opts[:inputs] || [],
      "outputs" => opts[:outputs] || []
    }

    case opts[:error_message] do
      nil -> event
      message -> Map.put(event, "errorMessage", message)
    end
  end

  @doc """
  The OpenLineage parent facet for a child of `run_id`, whose work is `job_name`:
  the run object carries only `runId`, and the job carries the package's namespace.
  """
  @spec parent_facet(String.t(), String.t()) :: map()
  def parent_facet(run_id, job_name) do
    %{
      "_producer" => @producer,
      "_schemaURL" => @parent_schema_url,
      "run" => %{"runId" => to_string(run_id)},
      "job" => %{"namespace" => @namespace, "name" => job_name}
    }
  end

  @doc """
  The input and output datasets of a run's recorded invocations, by structural
  name: a `read_only` target is an input, anything else an output. Only effects
  that happened (or may have) are counted; duplicates and order are dropped.
  """
  @spec datasets([map()]) :: %{inputs: [map()], outputs: [map()]}
  def datasets(invocations) do
    invocations
    |> Enum.filter(&(Map.get(&1, :status) in @dataset_statuses))
    |> Enum.map(fn row -> {direction(row), row.target} end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce(%{inputs: [], outputs: []}, fn {direction, name}, acc ->
      key = if direction == :input, do: :inputs, else: :outputs
      Map.update!(acc, key, &(&1 ++ [dataset(name)]))
    end)
  end

  defp direction(%{effects: %{"read_only" => true}}), do: :input
  defp direction(_invocation), do: :output

  defp dataset(name), do: %{"namespace" => @namespace, "name" => name, "facets" => %{}}

  # The event's facets: the host's map, with the package's parent facet over it,
  # so one parent run is named by one facet whatever the host provides.
  defp facets(host, parent), do: Map.merge(host || %{}, parent_facets(parent))

  defp parent_facets(%{run_id: run_id, job_name: job_name})
       when is_binary(run_id) and is_binary(job_name),
       do: %{"parent" => parent_facet(run_id, job_name)}

  defp parent_facets(_none), do: %{}

  defp host_facets(call) do
    case call.() do
      facets when is_map(facets) ->
        facets

      other ->
        Logger.warning(
          "open lineage run facets provider returned a non-map: #{inspect(other)}; facets dropped"
        )

        %{}
    end
  rescue
    error ->
      Logger.warning(
        "open lineage run facets provider raised: #{inspect(error.__struct__)}; facets dropped"
      )

      %{}
  catch
    kind, value ->
      Logger.warning(
        "open lineage run facets provider failed: #{inspect(kind)} #{inspect(value)}; facets dropped"
      )

      %{}
  end

  # A configured value that is not a facets provider is a host mistake. It must
  # not change a run's write, so the facets are dropped and the reason logged.
  defp bad_provider do
    Logger.warning(
      "open lineage run facets provider is not a module, function or pair; facets dropped"
    )

    %{}
  end

  defp time(nil), do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp time(%DateTime{} = at), do: DateTime.to_iso8601(at)

  defp call(call) do
    call.()
    :ok
  rescue
    error ->
      Logger.warning(
        "open lineage emitter raised: #{inspect(error.__struct__)}; event not emitted"
      )

      :error
  catch
    kind, value ->
      Logger.warning(
        "open lineage emitter failed: #{inspect(kind)} #{inspect(value)}; event not emitted"
      )

      :error
  end

  # A configured value that is not an emitter is a host mistake. It must not
  # change a run's write, so the event is dropped like one an emitter raised on.
  defp misconfigured do
    Logger.warning("open lineage emitter is not a module, function or MFA; event not emitted")
    :error
  end
end

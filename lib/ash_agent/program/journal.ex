# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Journal do
  @moduledoc """
  Where a tool program's effectful steps record their results, so that a program that
  crashed is resumed by running it again for the same invocation.

  A step that would change something claims its key before it acts. A claim with no result
  means an earlier run started the step and did not record how it ended; the step is then
  not run again unless the host answers for it (`c:AshAgent.Program.Host.recover/1`). A
  store that keeps claims exports `claim/2` and `release/2` together.

  A key is `{invocation_id, program_digest, step_path, input_digest}`: the invocation the
  program runs for, the program as written, the step's place in it (`"notes[3].body"`),
  and a digest of exactly what the step was about to send (the tool and its arguments, the
  table and its inputs). The same program asked for again is another invocation, so it acts
  again: a result is never carried from one request to the next. A step whose
  key is found returns the recorded result and calls nothing. So a program that
  crashed half-way resumes by being run again, and a step whose inputs changed runs
  afresh. Pure steps (FEEL) are cheap and are recomputed.

  The host supplies the store as `{module, state}`. For `ash_agent` hosts that is a
  table keyed like an invocation; `AshAgent.Program.Journal.Memory` is the in-memory
  store the package's tests use.
  """

  @type key ::
          {invocation_id :: String.t(), program_digest :: String.t(), path :: String.t(),
           input_digest :: String.t()}
  @type t :: {module(), term()}

  @doc "The recorded result for `key`, or `:error` when the step has not completed."
  @callback fetch(state :: term(), key()) :: {:ok, term()} | :error

  @doc "Records `result` under `key`."
  @callback put(state :: term(), key(), result :: term()) :: :ok

  @type claim :: :new | :restarted

  @doc """
  Records that the step `key` is about to act. `:new` the first time; `:restarted` when an
  earlier run claimed it and left no result. Read only when the module also exports `release/2`.
  """
  @callback claim(state :: term(), key()) :: claim()

  @doc "Forgets the claim on `key`, so the step runs again (its call returned an error)."
  @callback release(state :: term(), key()) :: :ok

  @optional_callbacks claim: 2, release: 2

  @doc false
  @spec fetch(t() | nil, key()) :: {:ok, term()} | :error
  def fetch(nil, _key), do: :error
  def fetch({module, state}, key), do: module.fetch(state, key)

  @doc false
  @spec put(t() | nil, key(), term()) :: :ok
  def put(nil, _key, _result), do: :ok
  def put({module, state}, key, result), do: module.put(state, key, result)

  @doc false
  @spec claim(t() | nil, key()) :: claim()
  def claim(nil, _key), do: :new

  def claim({module, state}, key),
    do: if(claims?(module), do: module.claim(state, key), else: :new)

  @doc false
  @spec release(t() | nil, key()) :: :ok
  def release(nil, _key), do: :ok

  def release({module, state}, key),
    do: if(claims?(module), do: module.release(state, key), else: :ok)

  defp claims?(module),
    do: function_exported?(module, :claim, 2) and function_exported?(module, :release, 2)
end

defmodule AshAgent.Program.Journal.Memory do
  @moduledoc """
  An in-memory journal, an `Agent` holding a map. For tests and for programs whose
  replay need not survive the process.

      {:ok, journal} = AshAgent.Program.Journal.Memory.start_link()
      options = [host: MyHost, invocation_id: id, journal: {AshAgent.Program.Journal.Memory, journal}]
      AshAgent.Program.run(spec, inputs, options)
  """

  @behaviour AshAgent.Program.Journal

  @doc "Starts an empty journal."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(options \\ []),
    do: Agent.start_link(fn -> %{entries: %{}, claims: MapSet.new()} end, options)

  @doc "Every recorded key and result."
  @spec entries(Agent.agent()) :: map()
  def entries(journal), do: Agent.get(journal, & &1.entries)

  @impl true
  def fetch(journal, key), do: Agent.get(journal, &Map.fetch(&1.entries, key))

  @impl true
  # The claim is kept: a second driver that claimed after this `put` still sees `:restarted`
  # and re-reads the result.
  def put(journal, key, result),
    do:
      Agent.update(
        journal,
        &Map.update!(&1, :entries, fn entries -> Map.put(entries, key, result) end)
      )

  @impl true
  def claim(journal, key) do
    Agent.get_and_update(journal, fn state ->
      if MapSet.member?(state.claims, key),
        do: {:restarted, state},
        else: {:new, Map.update!(state, :claims, &MapSet.put(&1, key))}
    end)
  end

  @impl true
  def release(journal, key) do
    Agent.update(journal, fn state -> Map.update!(state, :claims, &MapSet.delete(&1, key)) end)
  end
end

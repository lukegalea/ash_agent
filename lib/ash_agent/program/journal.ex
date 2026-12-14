# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Journal do
  @moduledoc """
  Where a tool program's effectful steps record their results, so that a program that
  crashed is resumed by running it again for the same invocation.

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

  @doc false
  @spec fetch(t() | nil, key()) :: {:ok, term()} | :error
  def fetch(nil, _key), do: :error
  def fetch({module, state}, key), do: module.fetch(state, key)

  @doc false
  @spec put(t() | nil, key(), term()) :: :ok
  def put(nil, _key, _result), do: :ok
  def put({module, state}, key, result), do: module.put(state, key, result)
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
  def start_link(options \\ []), do: Agent.start_link(fn -> %{} end, options)

  @doc "Every recorded key and result."
  @spec entries(Agent.agent()) :: map()
  def entries(journal), do: Agent.get(journal, & &1)

  @impl true
  def fetch(journal, key), do: Agent.get(journal, &Map.fetch(&1, key))

  @impl true
  def put(journal, key, result), do: Agent.update(journal, &Map.put(&1, key, result))
end

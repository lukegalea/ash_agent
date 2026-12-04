# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Host do
  @moduledoc """
  What a host supplies so a tool program can act. The package knows no tool, table,
  model or saved program: every effect goes through these callbacks.

  Each receives a `t:call/0`: the host's own context (the run, its actor, its
  narrowed toolset), the program's digest and the step's path, such as
  `"notes[3].body"`, so the host can key its own records the way the journal does.

  A host must route `call_tool/3` through its governed path (for `ash_agent`, an
  invocation of the run's toolset), so a program can never do what the run itself
  may not. `gate/2` is where the host rules on a whole program before any step
  runs (`AshAgent.Program.Preflight`).
  """

  @type call :: %{
          host_context: term(),
          program_digest: String.t(),
          path: String.t()
        }

  @doc "Calls the tool named `tool` with `args` (string keys)."
  @callback call_tool(tool :: String.t(), args :: map(), call()) ::
              {:ok, term()} | {:error, term()}

  @doc "Evaluates the decision table `table` with `inputs`."
  @callback decide(table :: String.t(), inputs :: map(), call()) ::
              {:ok, term()} | {:error, term()}

  @doc "A tool-free model call: `prompt` about `value` (nil when the step gives none)."
  @callback ask(prompt :: String.t(), value :: term(), call()) :: {:ok, term()} | {:error, term()}

  @doc "Runs the saved program `ref` with `inputs` and returns its result."
  @callback run_program(ref :: String.t(), inputs :: map(), call()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  Rules on a whole program before it runs, from its pre-flight verdict
  (`AshAgent.Program.Preflight.Verdict`). `:allow` runs it; anything else refuses it.
  """
  @callback gate(AshAgent.Program.Preflight.Verdict.t(), host_context :: term()) ::
              :allow | {:deny, term()} | {:defer, term()}

  @optional_callbacks decide: 3, ask: 3, run_program: 3, gate: 2
end

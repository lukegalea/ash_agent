# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Host do
  @moduledoc """
  What a host supplies so a tool program can act. The package knows no tool, table,
  model or saved program: every effect goes through these callbacks.

  Each effect receives a `t:call/0`: the host's own context (the run, its actor, its
  narrowed toolset), the invocation the program runs for, the digest of the program the
  step is in, and the step's path, such as `"notes[3].body"`, or
  `"north.notes[3].body"` in a saved program run by the step `north`. The invocation and
  the path name one effect, so a host can key its own records by them.

  A host must route `call_tool/3` through its governed path (for `ash_agent`, an
  invocation of the run's toolset), so a program can never do what the run itself
  may not. A host that keys those records by the invocation and the path implements
  `recover/1` to answer a restarted step from them. `gate/2` is where the host rules on a whole program before any step
  runs (`AshAgent.Program.Preflight`), and every host has one.

  `decide/3`, `ask/3` and `program/2` are optional: a program with a step that needs one
  the host does not have is refused before it runs.
  """

  @type call :: %{
          host_context: term(),
          invocation_id: String.t(),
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

  @doc """
  The saved program `ref`, as its document or parsed. Asked for once, before the program
  that names it is checked: what is returned here is what is checked, ruled on and run.
  """
  @callback program(ref :: String.t(), host_context :: term()) ::
              {:ok, map() | AshAgent.Program.Spec.t()} | {:error, term()}

  @doc """
  Rules on a whole program before it runs, from its pre-flight verdict
  (`AshAgent.Program.Preflight.Verdict`), which counts the saved programs it runs.
  `:allow` runs it; anything else refuses it.
  """
  @callback gate(AshAgent.Program.Preflight.Verdict.t(), host_context :: term()) ::
              :allow | {:deny, term()} | {:defer, term()}

  @doc """
  Answers for a step that an earlier run of the program started and left no recorded result:
  `{:ok, result}` from the host's own record, keyed by the invocation and the path; `:run`
  when the host can run it again safely (a call routed through a governed invocation keyed
  the same way returns the same request); or `{:error, reason}`. A host without this
  callback cannot answer, and the step is not run again.
  """
  @callback recover(call()) :: {:ok, term()} | :run | {:error, term()}

  @optional_callbacks decide: 3, ask: 3, program: 2, recover: 1
end

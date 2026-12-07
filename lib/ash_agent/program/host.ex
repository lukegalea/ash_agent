# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Host do
  @moduledoc """
  What a host supplies so a tool program can act. The package knows no tool: every
  effect goes through `call_tool/3`, and every program is ruled on as a whole by
  `gate/2`.

  Each call receives a `t:call/0`: the host's own context (the run, its actor, its
  narrowed toolset), the program's digest and the step's path, such as
  `"notes[3].body"`, and the lineage the program runs under
  (`AshAgent.Lineage`). The host can key its own records the way the journal does,
  and attribute a step's effect exactly like an ordinary call.

  A host must route `call_tool/3` through its governed path (for `ash_agent`, an
  invocation of the run's toolset), so a program can never do what the run itself
  may not. When a run gives `AshAgent.Program.run/3` its toolset, a tool step's
  arguments are already read as a governed call's (`AshAgent.Program.Steps`), so
  `call_tool/3` receives the action's inputs.
  """

  @type call :: %{
          host_context: term(),
          program_digest: String.t(),
          path: String.t(),
          lineage: map()
        }

  @doc "Calls the tool named `tool` with `args` (the action's inputs, string keys)."
  @callback call_tool(tool :: String.t(), args :: map(), call()) ::
              {:ok, term()} | {:error, term()}

  @doc """
  Rules on a whole program before it runs, from its pre-flight verdict
  (`AshAgent.Program.Preflight.Verdict`). `:allow` runs it; anything else refuses it.
  An exception is refused too: a gate that cannot answer never lets a program run.
  """
  @callback gate(AshAgent.Program.Preflight.Verdict.t(), host_context :: term()) ::
              :allow | {:deny, term()} | {:defer, term()}

  @optional_callbacks gate: 2
end

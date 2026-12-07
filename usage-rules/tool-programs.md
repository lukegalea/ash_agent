<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Tool programs

A program is a JSON document (`AshAgent.Program.Spec`) a model writes. Validate it
with `AshAgent.Program.parse/1`, check it with `AshAgent.Program.preflight/2`, then
run it with `AshAgent.Program.run/3`. Every failure is data: `{:invalid,
problems}`, `{:refused, verdict, reason}`, `{:inputs, problems}` or `{:failed,
error}`, each problem named by its path.

A program offers sequence, a branch, a bounded map, a governed tool call, FEEL glue,
whole-program pre-flight and a replay journal. It does **not** offer a decision
table, a model call or a call of another program.

## Host

Implement `AshAgent.Program.Host`:

1. `call_tool/3` must route through your governed invocation path, as the run's
   actor and with the `call()` lineage. A program never does what the run may not.
2. `gate/2` rules on the whole pre-flight verdict before anything runs. Under a
   mission, require the mission's approval to still hold and its write scope and
   pinned agent version to cover what the program would write.
3. Give `run/3` the run's `:toolset` (`AshAgent.Run.Toolset.build/3`): a step's
   arguments are then read exactly as an ordinary tool call's, and a tool outside
   the toolset is refused. Give it the run's `:lineage`: every host call carries it.
4. Supply a journal (`AshAgent.Program.Journal`) that survives the process when a
   program must resume. A NUL a tool returned is marked as visible text before it is
   stored.

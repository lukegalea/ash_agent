<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Tool programs

A tool program is a small JSON document a model writes once. It names tools from
the run's own toolset, glues their results with FEEL expressions, and compiles to a
Reactor whose steps are modules. The package validates the whole document, checks
what it could do at most, asks the host to rule on that whole, and only then runs
it. There is no model call in the loop: a program that lists forty files, reads
each one and keeps the long ones costs one tool call, not forty turns.

```elixir
{:ok, spec} = AshAgent.Program.parse(document)

verdict =
  AshAgent.Program.preflight(spec,
    tools: tool_names,
    effects: effects,
    max_tool_calls: 200
  )

{:ok, result} =
  AshAgent.Program.run(spec, %{"prefix" => "harness/lib"},
    host: MyApp.ProgramHost,
    host_context: %{run_id: run.id, actor: actor, tenant: tenant},
    toolset: AshAgent.Run.Toolset.build(version, actor, tenant),
    lineage: %{run_id: run.id, step_seq: 3, tool_call_id: "call_1", invocation_id: id},
    journal: {MyApp.ProgramJournal, %{run_id: run.id}}
  )
```

## What a program offers

- **Sequence**: steps run in the order their expressions require.
- **A branch**: `switch` runs the first case whose `when` holds, else its `default`.
- **A map with a bound**: `map` runs a body once per element of `over`, at most
  `max` elements, `concurrency` at a time. `filter`, `reduce` and `collect` shape
  the result.
- **A governed tool call**: every `tool` step is an effect of the run. When the run
  gives its `AshAgent.Run.Toolset`, a step's arguments are read by
  `AshAgent.Run.Toolset.request_args/2`, the same reading an ordinary tool call
  gets, and a tool outside the toolset is refused. The host calls it through its
  governed path, as the run's actor, with the run's lineage.
- **FEEL glue**: pure, total expressions (`AshAgent.Program.Feel`), so nothing in a
  program needs a sandbox.
- **Whole-program pre-flight** (`AshAgent.Program.Preflight`): every tool, the
  combined effects, the worst-case fan-out. The host rules once, on that verdict
  (`AshAgent.Program.Host.gate/2`), before any step runs. A gate that raises
  refuses the program.
- **Replay** (`AshAgent.Program.Journal`): a step whose `{program digest, path,
  arguments digest}` is recorded returns its recorded result; the program resumes
  by being run again. A NUL a tool returned is stored as visible text, so the first
  run and a replay read the same value.
- **Review**: `to_mermaid/2` draws the graph, and every step reports Reactor
  telemetry tagged with the program's digest.

## What a program does not offer

- **`decide`**: no decision table step. A host that has decision tables can expose
  one as a tool; a program calls it like any other tool.
- **`ask`**: no model call inside a program. A program is the part of the work that
  does not need a model; if a step needs one, the run takes another turn.
- **Calling another program**: a program cannot invoke a program. Composition is a
  host concern; nesting programs would make the fan-out bound and the gate's
  answer untrue, because the inner program is only known at run time.

These are deliberate omissions, not missing pieces. A program is data, its effects
are known before it runs, and the host rules on all of them at once.

## What the host supplies

`AshAgent.Program.Host` has two callbacks:

- `c:AshAgent.Program.Host.call_tool/3` runs one tool step. Route it through your
  governed invocation path, in the context the call carries. Never run a tool the
  run's toolset does not offer.
- `c:AshAgent.Program.Host.gate/2` rules on the pre-flight verdict. A read-only
  program may be allowed outright; a program that writes should consult the same
  approval that governs the run. For a run under a mission, that is
  `AshAgent.Mission.Approval.current?/1` and the mission's write scope and pinned
  agent version: the verdict names the writing tools, and the host decides whether
  they are in scope.

The journal is the host's too (`AshAgent.Program.Journal`): `{module, state}`
whose `fetch/2` and `put/3` record a step's result under its key.
`AshAgent.Program.Journal.Memory` is the in-memory store tests use.

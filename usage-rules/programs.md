<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent tool programs

`AshAgent.Program` runs a multi-tool workflow written once as a JSON document (by a model, say) with no model turn per
call. The document is checked whole, compiled to a `Reactor` and run in your process. The package knows no tool, table
or saved program: your host does every effect. A run's model is not offered programs by itself; to offer them, declare
a tool of your own that calls `AshAgent.Program.run/3`.

## Declare a host

```elixir
defmodule MyClinic.Programs.Host do
  @behaviour AshAgent.Program.Host

  @impl true
  def call_tool(tool, args, call) do
    # Your governed path, as the run's actor, over the run's own toolset.
    MyClinic.Programs.Tools.call(tool, args, call.host_context, "#{call.invocation_id}:#{call.path}")
  end

  @impl true
  def gate(%{read_only?: true}, _context), do: :allow
  def gate(verdict, _context), do: {:deny, {:writes, verdict.writes}}
end
```

| Callback | Required | Answers |
|---|---|---|
| `call_tool(tool, args, call)` | yes | `{:ok, result}` or `{:error, reason}`; `args` has string keys |
| `gate(verdict, host_context)` | yes | `:allow`, `{:deny, reason}` or `{:defer, reason}`; only `:allow` runs the program |
| `decide(table, inputs, call)` | for `decide` steps | `{:ok, result}` or `{:error, reason}` |
| `ask(prompt, value, call)` | for `ask` steps | `{:ok, result}` or `{:error, reason}`: a model call with no tools |
| `program(ref, host_context)` | for `program` steps | `{:ok, document_or_spec}` or `{:error, reason}` |
| `recover(call)` | no | `{:ok, result}`, `:run` or `{:error, reason}`: see "The journal" |

`call` is `%{host_context:, invocation_id:, program_digest:, path:}`. The invocation and the path (`"notes[3].body"`, or
`"north.notes[3].body"` inside the saved program the step `north` runs) name one effect.

## Run it

```elixir
AshAgent.Program.run(document, %{"clinic_id" => clinic_id},
  host: MyClinic.Programs.Host,
  host_context: context,
  invocation_id: invocation.id,
  journal: {MyClinic.Programs.Journal, context},
  tools: ["list_visits", "read_visit"],
  effects: %{"list_visits" => :read, "read_visit" => :read},
  actions: %{
    "list_visits" => {MyClinic.Visits.Visit, :list_ids},
    "read_visit" => {MyClinic.Visits.Visit, :read_one}
  },
  max_tool_calls: 51
)
```

It answers `{:ok, %AshAgent.Program.Result{value:, digest:, verdict:}}`, or `{:error, reason}` where `reason` is
`{:invalid, problems}`, `{:inputs, messages}`, `{:refused, verdict, problems_or_gate_answer}` or `{:failed, errors}`.

- `host:` and `invocation_id:` (a string) are required. Keep the id the same for every attempt of one request, so a
  second run resumes it, and use another for a new request.
- What you do not give is not allowed: `tools:` defaults to none, and `max_tool_calls:`, `max_asks:`, `max_decisions:`
  and `max_programs:` to 0. Each must be a whole number.
- `effects:` maps a tool name (a string) to `:read`; every other tool counts as writing. It is not read from your
  effects declarations: say `:read` only of a tool that only reads.
- `actions:` maps a tool name to the `{resource, action}` it runs. Always give it: without it nothing is type-checked
  and no `result_checks` run. A tool's `args` are then that action's inputs by name, and `call_tool/3` must return the
  action's value, not a summary of it.
- `max_concurrency:` and `timeout:` go to `Reactor.run/4`.

`preflight/2` (of a parsed spec, with the same options) gives the verdict without running; `parse/1` reports every
problem with its path; `json_schema/0` is the document's schema, for a model's tool description; `to_mermaid/2` draws
the graph.

## The document

```json
{
  "inputs": {"clinic_id": {"type": "string"}},
  "steps": [
    {"id": "visits", "kind": "tool", "tool": "list_visits", "args": {"clinic_id": "clinic_id"}},
    {"id": "notes", "kind": "map", "over": "visits.ids", "as": "visit_id", "max": 50,
     "steps": [{"id": "visit", "kind": "tool", "tool": "read_visit", "args": {"id": "visit_id"}}]},
    {"id": "long", "kind": "filter", "over": "notes", "where": "string length(item.notes) > 1000"},
    {"kind": "return", "value": "for v in long return v.id"}
  ]
}
```

- Step kinds: `tool`, `map`, `filter`, `reduce` and `collect` (the value of `expr`), `switch`, `decide`, `ask`,
  `program` and a last, optional `return`. `delegate` is refused.
- Every string in `args`, `inputs`, `over`, `where`, `expr`, `when` and `value` is a FEEL expression: quote a literal
  string (`"\"north\""`). Other JSON values in `args` and `inputs` are literals.
- A `map` needs a `max` (at most 10,000); `concurrency` is 4 unless set, at most 16. A program has at most 200 steps.
- Steps that name none of each other's results may run at the same time and in any order. Make a step read the result
  of one it must follow. Carry what a call needs in `host_context`, not in the process.
- Every step runs, whether or not a later one reads it (a `switch` runs only the chosen body), and a step that fails
  fails the run.

## What is checked before anything runs

- Every saved program (`program/2`, asked once per `ref`) is checked and counted with the one that runs it.
- Every tool is in `tools:`, the host has each callback a step needs, and the worst case (each step times the `max` of
  every map around it) fits each budget.
- With `actions:`, a step that cannot take what an earlier one gives refuses the program. What nothing proves is listed
  in the verdict's `unverified` and `unknown_outputs`; neither refuses it unless your `gate/2` does. Only a generic
  action's `returns` declares an output type.
- With `actions:`, a tool's answer is held to the declared type and then to the action's `result_checks` before a step
  reads it. When an answer can mean failure, give the action a check that rejects it (effects.md).

## The journal

Without `journal:`, nothing is replayed: a second run calls everything again. Implement `AshAgent.Program.Journal` over
a table for a run that must survive its process (`AshAgent.Program.Journal.Memory` is in memory only).

| Callback | Does |
|---|---|
| `fetch(state, key)` | `{:ok, result}` or `:error` |
| `put(state, key, result)` | records the result and keeps the claim; returns `:ok` |
| `claim(state, key)` | atomically: `:new` the first time, `:restarted` after |
| `release(state, key)` | forgets the claim; returns `:ok` |

1. `key` is `{invocation_id, program_digest, step_path, input_digest}`, so a step whose inputs changed runs afresh.
2. A `tool`, `decide` or `ask` step whose key is recorded returns the result and calls nothing.
3. Implement `claim/2` and `release/2`, both or neither. With them, a `tool` step that may change something (its action
   is not declared `read_only?` or `idempotent?`, and `effects:` does not say `:read`) claims its key before it acts.
   `decide` and `ask` steps claim nothing, so a crash can repeat them.
4. A claim with no result means a call started and was not recorded. The step does not run again unless `recover/1`
   answers: `{:ok, result}` from your own record, `:run` when a second call is safe, or `{:error, reason}`. A second
   driver sees the same while the first is still calling, so answer `:run` only if two calls are safe.
5. An `{:error, _}` from `call_tool/3` releases the claim, and the next run calls again. Return one only when the call
   did not happen or may be repeated.
6. A run lasts one request. To wait for a person or a timer, run the program again later from a job of your own, with
   the same `invocation_id`.

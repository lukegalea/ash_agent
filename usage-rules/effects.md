<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent effects declarations

`AshAgent.Effects` is a resource extension that says, per action, what the action does to the world. Anything that has
to decide whether an action is safe to run without asking (a tool loop, an editor's permission prompt, a process
engine) reads the declaration instead of guessing from the action's type or keeping its own list.

```elixir
defmodule MyClinic.Credential do
  use Ash.Resource, domain: MyClinic.Credentialing, extensions: [AshAgent.Effects]

  effects do
    action :read, kind: :read, read_only?: true, open_world?: false, intent: :inspect

    action :activate,
      kind: :edit,
      destructive?: false,
      idempotent?: true,
      approval: :four_eyes,
      approver_role: :credentialing_committee,
      approval_expires_in: [days: 3],
      intent: :execute,
      reconcile_with: :lookup_activation,
      preconditions: [:clinician_id]
  end
end
```

## Vocabulary

- `read_only?`, `destructive?`, `idempotent?`, `open_world?` are MCP's tool-annotation hints. Left out, they take MCP's
  defaults: not read-only, destructive, not idempotent, open-world. Declare what is true; the defaults are the
  cautious reading.
- `kind` is an ACP tool kind (`:read`, `:edit`, `:delete`, `:move`, `:search`, `:execute`, `:think`, `:fetch`,
  `:switch_mode`, `:other`) and is required.
- `approval` is `:none` (the default), `:confirm` (ask before it runs) or `:four_eyes` (a second person from
  `approver_role`, not the one asking). Which person decides is the approval posture in force
  (`AshAgent.Approval.Posture`); `:none` and `:confirm` are the same under every posture. `approval_expires_in`
  is a duration keyword list.
- `posture_floor?` (only with `approval: :four_eyes`) keeps the effect at `:standard` behaviour under every
  posture: another holder of the approver role approves, the requester excluded, always. Use it for the
  actions that change the posture itself.
- `asks_when_tainted?` (only with `approval: :none`) makes an effect ask a person (`:confirm`) when the run
  asking for it is `tainted?` — it has taken in a result from outside, which may be what asked for the call. An
  untainted run is asked nothing.
- `intent` is `:inspect`, `:propose`, `:approve`, `:test` or `:execute`.
- `reconcile_with` names a `:read` or generic action on the same resource that finds out whether an outside effect
  happened.
- `preconditions` name inputs of the action whose records must not change between approval and execution.
- `result_checks` name deterministic checks (`AshAgent.ResultCheck`, a module or `{module, opts}`) every result of the
  action passes before an agent run's model reads it. `verify_with` declares a verifier question judged over the result
  after the checks pass (`question`, `against`, `on_low: :record | :flag | :reject`, `judge`, `judge_opts`,
  `recorder`). Both run on in-loop reads and governed calls alike (`AshAgent.Run.ToolResult`), and both are part of the
  target's digest: changing them is a new tool, as changing its schema is.
- A tool program (`AshAgent.Program`) holds a tool's answer to its action's declared type and `result_checks` when the
  host names the action in `:actions` (`AshAgent.Program.Types`); it does not ask `verify_with`. When an action can
  answer that it failed (`{"ok": false}`), give it a check that rejects that answer, so no later step reads it as a
  result. Prefer a real error from the action where you own it.
- `edits` lists the resources the action may write through other actions, each with the action types it may run on
  it: `edits: [{MyClinic.Referral, [:update]}]`. The footprint already holds the action's own resource and type and
  what its `manage_relationship` changes can write (`AshAgent.Effects.Footprint.derive/2`); declare what change
  modules, hooks, generic action implementations and inline signal listeners write. It is part of the target's digest
  only when declared. It describes code: a write outside it is reported, never refused.
- `needs` names the outside resources the action touches, from the closed set (`:clock`, `:random`, `:http`,
  `:llm`, `:fs`, `:tasks`; `AshAgent.Effects.Effect.needs/0`). `:clock` reads wall or monotonic time,
  `:random` draws randomness, `:http` reaches a provider transport, `:llm` calls a model, `:fs` touches files
  outside the data layer, `:tasks` enqueues jobs or starts processes outside the action's transaction. The data
  layer is the application's own state and is not a need. It is part of the target's digest only when declared.
- `fails` names the exception modules (each defining `exception/1`) the action may raise; Ash error classes
  qualify. Part of the target's digest only when declared.

## Rules

1. `read_only?: true` only on an Ash `:read` action. A generic action that only looks things up is still not
   read-only: give it `kind: :search` (or `:read`, `:fetch`) and leave the hint alone, or make it a `:read` action.
2. The declaration on your own action is authoritative. Hints read from a foreign MCP server are untrusted input and
   never relax anything.
3. Read declarations with `AshAgent.Effects.Info.effect/2`. It answers `nil` for an undeclared action; treat that as
   MCP's defaults (it writes, and asks first), never as harmless.
4. Add `AshAgent.Effects.Domain` to every domain that exposes ash_ai tools. An exposed action without a declaration
   is a compile error when its resource uses `AshAgent.Effects`, and a compile warning otherwise.
5. A check that must hold before a model reads a result is a `result_check`, not a judge: a check that refuses,
   raises or gives no ruling withholds the result, and the model reads only that it was withheld and why. Keep the
   reason free of the result itself. A judge's low verdict withholds only with `on_low: :reject`; `:record` (the
   default) and `:flag` pass the result.
6. Spark reports these verifier errors as compile diagnostics, so build with `mix compile --warnings-as-errors` for
   them to fail the build.
7. Declare `needs` from the closed set; a `read_only?` action never needs `:tasks` (`:fs` is legal —
   reading files does not modify the environment); `fails` names exception modules. A non-live invocation of a target with an unmet need refuses `AshAgent.Provide.NotProvided`
   instead of touching the resource.
8. Run a governed action under `AshAgent.Effects.Footprint.assert_within!/5` in its test, passing the host's own
   audit and lineage resources as `machinery:`. The invocation executor emits `[:ash_agent, :footprint, :undeclared]`
   (measurements `%{count: 1}`; metadata `target`, `resource`, `action_type`, never a value) for a write outside the
   footprint, and lets it go ahead. List the host's machinery resources once, in the `invocation` section's
   `footprint_machinery`. Writes made in another process, through a raw `Repo` call or by a database trigger are not
   seen.

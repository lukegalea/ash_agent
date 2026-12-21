<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# The review packet

A person who approves an invocation is shown a packet: what would run, why it was asked for, with which arguments,
what the run wrote, whether the approval still binds the request, and what the request's trace says. The package owns
the rules that turn facts into those sections (`AshAgent.ReviewPacket`); the host owns the reading. The two never mix:
the package reads no table and holds no actor, so two hosts that read differently show the same packet from the same
facts.

| Section | Rule | Host supplies |
|---|---|---|
| target | `AshAgent.ReviewPacket.target/2` | the invocation, the resolved target |
| arguments | `arguments/3`: named and typed by the target's tool schema; a sensitive input is `:sensitive` | the stored arguments, read as the viewer |
| edits | `AshAgent.ReviewPacket.EditSet` | the change log, the records, the patches, the digest key |
| digest, currency | `currency/2`: current, stale, decided or unknown | the check that says why a bound request no longer holds |
| evidence, decisions | `evidence/3`, `decisions/2` | the trace and the names of the sources it reads |
| due, escalation, questions | `due/2`, `AshAgent.ReviewPacket.Escalation` | the task, its events, its information tasks |

## What a packet never says

- **Unknown is not none.** A source that failed, timed out or has more makes its section `{:incomplete, ..., why}`. "No
  decision was evaluated" is said only when the decision records were read whole and hold none.
- **Unknown is not current.** Whatever `currency/2` cannot establish (nothing bound, a check that raised, a row the
  reader cannot read) is `{:unknown, why}`.
- **An incomplete edit set has no digest.** `EditSet.seal/4` returns `{:incomplete, reasons}` unless the log was read
  whole, the run has run, every part is known and the host has a key. The digest is keyed (`AshAgent.DigestKey`) and
  covers the run's own events and the ordered per-file digests, not the record fields.
- **A footprint is a flag.** `EditSet.footprint/3` lists the writes outside what the target declares
  (`AshAgent.Effects.Footprint`), never blocks one.
- **The reason is a claim.** It is the requester's own text, an agent's as often as a person's; render it as escaped
  text.

## A host reads, then calls

```elixir
def build(task, opts) do
  invocation = read_invocation_as_viewer(task, opts)
  trace = read_trace_as_viewer(invocation, opts)
  names = MyClinic.Execution.source_names()

  %{
    target: AshAgent.ReviewPacket.target(invocation, AshAgent.Invocation.Target.resolve(invocation.target)),
    currency: AshAgent.ReviewPacket.currency(invocation, &my_stale_reason/1),
    evidence: AshAgent.ReviewPacket.evidence(invocation, trace, names),
    decisions: AshAgent.ReviewPacket.decisions(trace, names)
  }
end
```

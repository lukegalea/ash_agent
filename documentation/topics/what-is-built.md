<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# What is built

Nothing has been released yet. Back to the [README](../../README.md).

Built: the effects declaration (`AshAgent.Effects`, with declared `edits` and the derived write
footprint), the invocation fragment (`AshAgent.Invocation`) with its execution paths, typed failure, argument
digests and reconciliation of outside work, and the `Governed` validation; agent versions (`AshAgent.AgentVersion`,
declared in code with `AshAgent.Agent`); durable agent runs (`AshAgent.Run` and `AshAgent.Step`) — the step cycle
with leases and budgets, and steps journaled in the run's own transaction; missions (`AshAgent.Mission`: goal,
envelope, write scope, a person's approval, and the done-condition behaviour) with bounded delegation
(`AshAgent.Delegation`); the supporting fragments (`AshAgent.Workspace`, `AshAgent.ToolCall`, `AshAgent.Checkpoint`,
`AshAgent.Objection`) and the role instructions (`AshAgent.Roles`); tool programs (`AshAgent.Program`: the JSON
document a model writes, validated, then compiled to a module-backed Reactor with FEEL value expressions, checked
in full before any of it runs, and resumed after a crash from its step journal); declared verification
(`AshAgent.VerifyWith`: a judge rules on a prompt-backed action's result after it succeeds, and the host's recorder
keeps the verdict); and OpenLineage run events (`AshAgent.OpenLineage`: START, COMPLETE and FAIL, a parent facet,
datasets from the run's recorded effects, and host run facets — with no OpenLineage dependency: the host names the
emitter). Also built: a deterministic check of a tool result before the model reads it (`AshAgent.ResultCheck`), the
`AshAgent.Evidence` and `AshAgent.Span` fragments, the pure rules of what a reviewer is shown
(`AshAgent.ReviewPacket`), the gathering of a run's recorded facts (`AshAgent.Run.Readings`) and the four roles
declared as agents (`AshAgent.Roles.Agent`). The [changelog](../../CHANGELOG.md) records changes as they land.

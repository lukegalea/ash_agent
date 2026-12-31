<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Rules for working with AshAgent

## Status

Built: the effects extension, the invocation fragment with its execution paths, typed failure and reconciliation of
outside work whose outcome is unknown, the `Governed` validation that keeps a governed action behind its invocation,
the behaviours and the protocol it calls, the agent version fragment with code-declared agents, and durable agent
runs (the run and step fragments, the step cycle and the runtime behaviour), and the execution-history behaviour
(`AshAgent.Execution.Source`, with the six shared statuses in `AshAgent.Execution.Status`), and approvals: what an
approval binds and whether it still holds (`AshAgent.Invocation.Approval`), the approver facts behaviour
(`AshAgent.Approval.Authority`) and the tenant approval posture (`AshAgent.Approval.Posture`), and missions: the
mission fragment (goal, criteria lock, envelope, write scope, a person's approval), the run binding, and the
done-condition behaviour that decides when a run under a mission is done (`AshAgent.Mission.DoneCondition`), and
bounded delegation: a run starts a narrowed child run on a share of its budget (`AshAgent.Delegation`, opt-in).
Also built: tool programs, a multi-tool workflow written as data, checked whole and run with no model turn per call
(`AshAgent.Program`), and the provide seam, which stands in for the outside world an action declares it needs
(`AshAgent.Provide`).

## Understanding AshAgent

AshAgent records requests for effects (invocations) and durable agent runs for an Ash application. It ships
declarations; the application turns them into resources.

- **The package declares** Spark fragments with attributes, actions, changes, validations, calculations and a state
  machine; an extension for declaring an action's effects; and behaviours for the executing principal, approvals and
  execution history.
- **The host supplies** the base resource and data layer, tenancy, ownership, policies, ash_oban triggers and their
  workers, audit and encryption at rest.

## Rules

1. Include a fragment on a resource built from your own base resource. Do not copy its attributes or actions.
2. Write policies, tenancy and triggers on your own resource. The fragments contain none and will not.
3. Implement the behaviours in your application. The package never reads your actor, tenant or grant data directly.
4. Do not add a reference to Phoenix, or to any application, to this package. CI fails on one
   (`scripts/check-boundary.sh`).
5. This package defines no mix tasks.
6. OpenLineage run facets (`config :ash_agent, :open_lineage_run_facets`) carry structural names
   only — what a run is about, never its input, its answer or a data value. The package's own
   `parent` facet wins a key clash with a host's.

## Sub-rules

- [effects](usage-rules/effects.md): declaring what each action does to the world, checking exposed tools, and the
  provide seam.
- [programs](usage-rules/programs.md): declaring a host for tool programs and running one.
- [fragments](usage-rules/fragments.md): the invocation, agent version, run, step, delegation and mission fragments
  and how to include them.
- [triggers](usage-rules/triggers.md): the ash_oban triggers a host declares.
- [host-behaviours](usage-rules/host-behaviours.md): the behaviours a host implements.

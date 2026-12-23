<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent

<!-- package-card:overview:start -->

Governed invocations and durable agent runs for Ash Framework hosts: Spark fragments, an effects extension and host behaviours. The host supplies the base resource, data layer, tenancy, policies and triggers.

- **Status:** early. 0.1.0, unreleased, git only. Breaking changes are listed in the changelog.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** underneath it: every rung uses this. It records what people and models ask for, whether it was approved and what came back.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Declare what an action does to the world:

```elixir
use Ash.Resource, extensions: [AshAgent.Effects]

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
```

Then include the invocation fragment on your own resource, which records each
request to run such an action:

```elixir
defmodule MyClinic.Execution.Invocation do
  use Ash.Resource,
    domain: MyClinic.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Invocation]

  postgres do
    table "invocations"
    repo MyClinic.Repo
  end

  invocation do
    execution_identity MyClinic.ExecutionIdentity
    digest_key MyClinic.InvocationDigestKey
  end
end
```

A repeat request with the same key returns the same row. Triggers, policies
and tenancy are yours to add; see [the fragments rules](usage-rules/fragments.md).

## Why keep this record

When an agent, a process engine or a person asks an application to send a
message, change a record or call an outside service, someone may need to know
afterwards what was asked, with which arguments, on whose authority, whether
it was approved and what came back. With that record a request can be retried
without doing the work twice.

## What the host supplies

The package ships declarations, not finished resources. Your application
supplies the base resource and data layer, tenancy and ownership, policies,
ash_oban triggers (and so the workers, queues and schedules), audit and
encryption at rest, and implementations of the package's behaviours. The full
split is in [What the host supplies](documentation/topics/what-the-host-supplies.md).

## Installation

The Hex package named `ash_agent` belongs to an unrelated project, and an
application cannot depend on both. This package is not on Hex:

```elixir
def deps do
  [
    {:ash_agent, github: "lukegalea/ash_agent"}
  ]
end
```

It needs Elixir 1.20 or later. The test suite runs on Postgres 16.

It depends on `ash`, `spark`, `ash_ai`, `req_llm`, `ash_state_machine`,
`ash_oban`, `reactor`, `boxic_feel`, `jcs`, `telemetry` and `scoped_env`
(pinned to a GitHub tag). `igniter` and `sourceror` are optional, for the
install helper `AshAgent.Install`. A Phoenix package arrives transitively
through `ash_ai`; see [The boundary](documentation/topics/the-boundary.md).

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_ai` | A model's tool loop recorded as a durable run with its steps. | required dependency | [code](lib/ash_agent/run/stepper.ex) |
| `ash_state_machine` | Invocations and runs move only through declared states. | required dependency | [code](lib/ash_agent/invocation.ex) |
| `ash_oban` | Your triggers execute approved requests and step runs on your Oban instance. | required dependency | [code](lib/ash_agent/invocation.ex) |
| `ash_acceptance` | A run under a mission is judged done against acceptance criteria. | joined by the host, or by the other package | [code](lib/ash_agent/mission/done_condition/default.ex) |
| `ash_open_lineage` | Agent runs can be reported as OpenLineage events through an emitter the host names. | joined by the host, or by the other package | [code](lib/ash_agent/open_lineage.ex) |
| `ash_acp` | ash_enterprise answers agent-client permission requests from an action's effects declaration. | joined by the host, or by the other package | [code](lib/ash_agent/effects/info.ex) |
| `ash_ontology` | The generated model description records each action's effects declaration. | joined by the host, or by the other package | [code](lib/ash_agent/effects/info.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`AshAgent.Effects`](lib/ash_agent/effects.ex) | extension: what an action does to the world |
| [`AshAgent.Invocation`](lib/ash_agent/invocation.ex) | fragment: one row per request for an effect |
| [`AshAgent.AgentVersion`, `AshAgent.Agent`](lib/ash_agent/agent.ex) | fragment and code declaration of an agent |
| [`AshAgent.Run`, `AshAgent.Step`](lib/ash_agent/run.ex) | fragments: durable agent runs |
| [`AshAgent.Mission`, `AshAgent.Delegation`](lib/ash_agent/mission.ex) | fragments: approved goals and bounded child runs |
| [`AshAgent.Program`](lib/ash_agent/program.ex) | a model-written tool program, checked before it runs |
| [`AshAgent.VerifyWith`](lib/ash_agent/verify_with.ex) | a judge rules on a result after the action succeeds |
| [`AshAgent.ReviewPacket`](lib/ash_agent/review_packet.ex) | pure rules of what a reviewer is shown |
| [`AshAgent.Install`](lib/ash_agent/install.ex) | Igniter helper for a host's own install task |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

- [Check an agent's mission](https://github.com/lukegalea/ash_enterprise/blob/main/docs/journeys/en/check_an_agents_mission.md)

A worked example that CI runs: [`test/ash_agent/invocation_host_test.exs`](test/ash_agent/invocation_host_test.exs).

<!-- package-card:journeys:end -->

## What it does not do

<!-- package-card:limits:start -->

- It ships no resources, policies, triggers or UI. Your application supplies them.
- It needs a data layer that supports filtered updates. It is tested on Postgres.
- It defines no Mix tasks.
- It brings `ash_ai`, and with it a Phoenix package, into your dependency tree.
- An application cannot use it together with the Hex package of the same name.
- It is early: fragments gain columns, and hosts then generate migrations.

<!-- package-card:limits:end -->

## Guides

- [What is built](documentation/topics/what-is-built.md): each part and its module.
- [What the host supplies](documentation/topics/what-the-host-supplies.md): the split between package and application.
- [Approval postures](documentation/topics/approval-postures.md): who may decide an approval.
- [The review packet](documentation/topics/the-review-packet.md): what a reviewer is shown.
- [The boundary](documentation/topics/the-boundary.md): what may not enter the dependency tree.
- [Bounded delegation](documentation/adr/0001-bounded-delegation.md): the decision behind child runs.
- [Usage rules](usage-rules.md) and [changelog](CHANGELOG.md).

## Development

The toolchain and the test database come from [devenv](https://devenv.sh):

```bash
devenv up -d                   # start the test host's Postgres
devenv shell -- mix test       # run the suite
devenv shell -- scripts/check-boundary.sh
```

The suite runs against a test host in `test/support`: plain `Ash.Resource`
modules on Postgres. Its migrations are generated with
`MIX_ENV=test mix ash.codegen <name>`. Run `bin/install-hooks` once per clone
to get a pre-push hook that runs CI's static checks (`scripts/pre-ci`).

## Licence

MIT. See [LICENSE](LICENSE).

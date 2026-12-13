# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Run do
  @moduledoc """
  A run resource that delegates: `AshAgent.Delegation` beside `AshAgent.Run`, with a journal and
  invocations of its own. `AshAgent.Test.Run` is the same host without it, so the suite shows both.

  Every update is under `optimistic_lock(:revision)`, as on `AshAgent.Test.Run`, unless a test
  turns that off (`AshAgent.Test.Delegating.Locked`): a write to a run that a child or a person
  moved meanwhile matches no row. A create may be given the `traceparent`
  a host would set from its current span (`Process.put(:test_traceparent, value)`).
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshAgent.Effects],
    fragments: [AshAgent.Run, AshAgent.Delegation]

  postgres do
    table "delegating_runs"
    repo AshAgent.Test.Repo
  end

  # Strict: a read or write the package makes without the tenant raises.
  multitenancy do
    strategy :attribute
    attribute :clinic_id
  end

  attributes do
    attribute :clinic_id, :string, allow_nil?: false, public?: true
    attribute :revision, :integer, allow_nil?: false, default: 0, public?: true
  end

  run do
    agent_version(AshAgent.Test.AgentVersion)
    step(AshAgent.Test.Delegating.Step)
    invocation(AshAgent.Test.Delegating.Invocation)
    runtime(AshAgent.Test.Runtime)
    mission(AshAgent.Test.Mission)
    done_condition(AshAgent.Test.DoneCondition)
  end

  effects do
    action :delegate,
      kind: :execute,
      destructive?: false,
      open_world?: false,
      intent: :execute
  end

  changes do
    change AshAgent.Test.Run.SeesSubject, on: [:create]
    change AshAgent.Test.Delegating.Traced, on: [:create]
    change AshAgent.Test.Delegating.Gated, on: [:create, :update]
    change AshAgent.Test.Delegating.Locked, on: [:update]
    change AshAgent.Test.Audited, on: [:create, :update]
  end
end

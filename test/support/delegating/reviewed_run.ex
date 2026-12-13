# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.ReviewedRun do
  @moduledoc """
  `AshAgent.Test.Delegating.Run` on a host where a person confirms each `delegate` call first. It
  reads and writes the same rows.
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshAgent.Effects],
    fragments: [AshAgent.Run, AshAgent.Delegation]

  postgres do
    table "delegating_runs"
    repo AshAgent.Test.Repo
    migrate? false
  end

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
      approval: :confirm,
      intent: :execute
  end

  changes do
    change optimistic_lock(:revision), on: [:update]
  end
end

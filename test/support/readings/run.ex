# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Readings.Run do
  @moduledoc """
  A run resource for the readings gatherer: `AshAgent.Delegation` beside `AshAgent.Run`, with
  the timestamps a host's base resource supplies, and a policy that lets a reader with the
  role `:member` read runs and journals (`AshAgent.Test.Readings.Invocation` lets only an
  `:admin` read calls).
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects],
    fragments: [AshAgent.Run, AshAgent.Delegation]

  postgres do
    table "readings_runs"
    repo AshAgent.Test.Repo
  end

  attributes do
    create_timestamp :created_on, public?: true
    update_timestamp :modified_on, public?: true
    attribute :visible?, :boolean, allow_nil?: false, default: true, public?: true
  end

  run do
    agent_version(AshAgent.Test.AgentVersion)
    step(AshAgent.Test.Readings.Step)
    invocation(AshAgent.Test.Readings.Invocation)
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

  policies do
    # Who may write is not what these hosts are for.
    policy action_type([:create, :update, :action]) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(visible? == true)
    end
  end

  # A `:clerk` reads the row and not this field of it, and a `:without_<field>` not that one.
  field_policies do
    field_policy :variables do
      forbid_if actor_attribute_equals(:role, :clerk)
      authorize_if always()
    end

    field_policy :status do
      forbid_if actor_attribute_equals(:role, :without_status)
      authorize_if always()
    end

    field_policy :fixtures do
      forbid_if actor_attribute_equals(:role, :without_fixtures)
      authorize_if always()
    end

    field_policy :mission_id do
      forbid_if actor_attribute_equals(:role, :without_mission_id)
      authorize_if always()
    end

    field_policy :tainted? do
      forbid_if actor_attribute_equals(:role, :without_tainted?)
      authorize_if always()
    end

    field_policy :output do
      forbid_if actor_attribute_equals(:role, :without_output)
      authorize_if always()
    end

    field_policy :* do
      authorize_if always()
    end
  end
end

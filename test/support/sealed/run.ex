# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Run do
  @moduledoc """
  The run of a host that encrypts content at rest, with `ash_cloak`: every attribute of the
  fragment that may be sealed is, so a place in the package that writes or reads one by name
  fails here (`AshAgent.SealedTest` takes a run through its whole life on it).
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshAgent.Effects, AshCloak],
    fragments: [AshAgent.Run, AshAgent.Delegation]

  @content [:input, :output, :variables, :blocked_reason, :park_evidence, :verdict]

  postgres do
    table "sealed_runs"
    repo AshAgent.Test.Repo
  end

  cloak do
    vault({AshAgent.Test.Sealed.Vault, :resolve, []})
    attributes(@content)
    encrypt_nil?(false)
  end

  attributes do
    attribute :revision, :integer, allow_nil?: false, default: 0, public?: true
  end

  run do
    agent_version(AshAgent.Test.AgentVersion)
    step(AshAgent.Test.Sealed.Step)
    invocation(AshAgent.Test.Sealed.Invocation)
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
    change {AshAgent.Test.Sealed.SealArguments, fields: @content}, on: [:create, :update]
    change optimistic_lock(:revision), on: [:update]
  end
end

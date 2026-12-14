# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Invocation do
  @moduledoc """
  The test host's invocation resource: the `AshAgent.Invocation` fragment on a plain
  `Ash.Resource` over Postgres, with no tenancy, policies, audit or triggers. It shows the
  fragment needs nothing a particular host supplies beyond the `invocation` section.

  Every update is under `optimistic_lock(:revision)`, unless a test turns that off
  (`AshAgent.Test.Locked`).
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Invocation]

  postgres do
    table "invocations"
    repo AshAgent.Test.Repo
  end

  # A host supplies its own timestamps; an execution source orders entries by this one
  # (`AshAgent.Test.InvocationSource`).
  attributes do
    create_timestamp :inserted_at, public?: true
    attribute :revision, :integer, allow_nil?: false, default: 0, public?: true
  end

  invocation do
    execution_identity(AshAgent.Test.ExecutionIdentity)
    digest_key(AshAgent.Test.DigestKey)
    release_manifest(AshAgent.Test.ReleaseManifest)
    run(AshAgent.Test.Run)
    authority(AshAgent.Test.Authority)
  end

  changes do
    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Run}, on: [:update]
    change AshAgent.Test.Locked, on: [:update]
    change AshAgent.Test.Audited, on: [:create, :update]
  end
end

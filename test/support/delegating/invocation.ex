# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Invocation do
  @moduledoc "The tool calls of `AshAgent.Test.Delegating.Run`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Invocation]

  postgres do
    table "delegating_invocations"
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

  invocation do
    execution_identity(AshAgent.Test.ExecutionIdentity)
    digest_key(AshAgent.Test.DigestKey)
    release_manifest(AshAgent.Test.ReleaseManifest)
    run(AshAgent.Test.Delegating.Run)
    authority(AshAgent.Test.Authority)
    pass_execution_context?(true)
  end

  changes do
    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Delegating.Run}, on: [:update]
    change AshAgent.Test.Locked, on: [:update]
    change AshAgent.Test.Audited, on: [:create, :update]
  end
end

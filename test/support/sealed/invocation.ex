# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Invocation do
  @moduledoc "The tool calls of `AshAgent.Test.Sealed.Run`, their content encrypted."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshCloak],
    fragments: [AshAgent.Invocation]

  @content [:args, :result, :rejection_details]

  postgres do
    table "sealed_invocations"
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

  invocation do
    execution_identity(AshAgent.Test.ExecutionIdentity)
    digest_key(AshAgent.Test.DigestKey)
    release_manifest(AshAgent.Test.ReleaseManifest)
    run(AshAgent.Test.Sealed.Run)
    authority(AshAgent.Test.Authority)
  end

  changes do
    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Sealed.Run}, on: [:update]
    change {AshAgent.Test.Sealed.SealArguments, fields: @content}, on: [:create, :update]
    change optimistic_lock(:revision), on: [:update]
  end
end

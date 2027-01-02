# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Readings.Invocation do
  @moduledoc """
  The calls of `AshAgent.Test.Readings.Run`. An `:admin` reads every call; a `:member` reads
  only those that are `shared?`, and is shown the ones made for them (`owner_id`).
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [AshAgent.Invocation]

  postgres do
    table "readings_invocations"
    repo AshAgent.Test.Repo
  end

  attributes do
    create_timestamp :created_on, public?: true
    update_timestamp :modified_on, public?: true
    attribute :owner_id, :uuid, public?: true
    attribute :shared?, :boolean, allow_nil?: false, default: false, public?: true
    attribute :revision, :integer, allow_nil?: false, default: 0, public?: true
  end

  relationships do
    belongs_to :approval_task, AshAgent.Test.Readings.Task do
      define_attribute? false
      source_attribute :approval_task_id
    end
  end

  invocation do
    execution_identity(AshAgent.Test.ExecutionIdentity)
    digest_key(AshAgent.Test.DigestKey)
    release_manifest(AshAgent.Test.ReleaseManifest)
    run(AshAgent.Test.Readings.Run)
    authority(AshAgent.Test.Authority)
  end

  changes do
    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Readings.Run}, on: [:update]
  end

  policies do
    # Who may write is not what these hosts are for.
    policy action_type([:create, :update, :action]) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if actor_attribute_equals(:role, :admin)
      authorize_if expr(shared? == true)
    end
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Invocation do
  @moduledoc "The tool calls of `AshAgent.Test.Sealed.Run`, their content encrypted."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshCloak, AshOban],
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

  oban do
    triggers do
      trigger :execute do
        action :execute
        where expr(status == :ready)
        read_action :read
        stream_with :full_read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.ExecuteWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.ExecuteScheduler
      end

      trigger :reconcile do
        action :reconcile
        where expr(status in [:executing, :dispatched, :outcome_unknown])
        read_action :read
        stream_with :full_read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.ReconcileWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.ReconcileScheduler
      end
    end
  end

  changes do
    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Sealed.Run}, on: [:update]
    change {AshAgent.Test.Sealed.SealArguments, fields: @content}, on: [:create, :update]
    change optimistic_lock(:revision), on: [:update]
  end
end

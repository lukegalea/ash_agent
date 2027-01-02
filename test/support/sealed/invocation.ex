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

      trigger :apply_decision do
        action :apply_decision
        where expr(status == :awaiting_approval)
        read_action :read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.ApplyDecisionWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.ApplyDecisionScheduler
      end

      trigger :provide_info do
        action :provide_info
        where expr(status == :request_info)
        read_action :read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.ProvideInfoWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.ProvideInfoScheduler
      end

      trigger :apply_resolution do
        action :apply_resolution
        where expr(status == :outcome_unknown)
        read_action :read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.ApplyResolutionWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.ApplyResolutionScheduler
      end

      trigger :cancel do
        action :request_cancel
        where expr(status != :cancelled)
        read_action :read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.CancelWorker
        scheduler_module_name AshAgent.Test.Sealed.Invocation.CancelScheduler
      end

      trigger :collect do
        action :collect
        where expr(status != :cancelled)
        read_action :read
        queue :sealed
        scheduler_cron false
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.CollectWorker
      end
    end

    scheduled_actions do
      schedule :invoke, "0 0 1 1 *" do
        action :invoke
        max_attempts 2
        action_input %{target: "CANARY.no_such_target", key: "scheduled"}
        queue :sealed
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Invocation.InvokeWorker
      end
    end
  end

  actions do
    # The host's own.
    update :collect do
      accept []
      require_atomic? false
      change after_action(fn _changeset, _row, _context -> raise "no CANARY to collect" end)
    end
  end

  changes do
    # What a host's own change says, when a test has it refuse.
    change fn changeset, _context ->
             case Process.get(:sealed_refusal) do
               nil -> changeset
               message -> Ash.Changeset.add_error(changeset, field: :status, message: message)
             end
           end,
           on: [:update]

    change {AshAgent.Run.Changes.Wake, run: AshAgent.Test.Sealed.Run}, on: [:update]
    change {AshAgent.Test.Sealed.SealArguments, fields: @content}, on: [:create, :update]
    change optimistic_lock(:revision), on: [:update]
  end
end

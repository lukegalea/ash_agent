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
    extensions: [AshAgent.Effects, AshCloak, AshOban],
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

  oban do
    triggers do
      trigger :step do
        action :step
        where expr(needs_step)
        read_action :read
        stream_with :full_read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        lock_for_update? false
        actor_persister :none
        default_actor %{id: "machinery"}
        on_error :gave_up
        worker_module_name AshAgent.Test.Sealed.Run.StepWorker
        scheduler_module_name AshAgent.Test.Sealed.Run.StepScheduler
      end

      trigger :recover do
        action :recover
        where expr(status == :running and lease_expires_at <= now())
        read_action :read
        stream_with :full_read
        queue :sealed
        scheduler_cron "* * * * *"
        max_attempts 2
        actor_persister :none
        default_actor %{id: "machinery"}
        worker_module_name AshAgent.Test.Sealed.Run.RecoverWorker
        scheduler_module_name AshAgent.Test.Sealed.Run.RecoverScheduler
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
        worker_module_name AshAgent.Test.Sealed.Run.CancelWorker
        scheduler_module_name AshAgent.Test.Sealed.Run.CancelScheduler
      end
    end
  end

  effects do
    action :delegate,
      kind: :execute,
      destructive?: false,
      open_world?: false,
      intent: :execute
  end

  actions do
    update :gave_up do
      description "What a host does when a step has failed for the last time: here, tells the test."
      accept []
      require_atomic? false
      argument :error, :term

      change fn changeset, _context ->
        send(self(), {:gave_up, Ash.Changeset.get_argument(changeset, :error)})
        changeset
      end
    end
  end

  changes do
    change {AshAgent.Test.Sealed.SealArguments, fields: @content}, on: [:create, :update]
    change optimistic_lock(:revision), on: [:update]
  end
end

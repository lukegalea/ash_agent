# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Domain do
  @moduledoc """
  The test host's domain.

  The test host plays the part of an application that consumes this package. It
  uses plain `Ash.Resource` with no base resource of its own, so the suite shows
  that nothing in the package depends on any particular host.
  """

  use Ash.Domain, validate_config_inclusion?: false, extensions: [AshAi]

  tools do
    tool :checks_in_run, AshAgent.Test.CredentialCheck, :in_run do
      description "SYNTHETIC: the clinic's credential checks, as an agent run sees them."
      action_parameters([])
    end

    tool(:delegate, AshAgent.Test.Delegating.Run, :delegate)
    tool(:delegate_sealed, AshAgent.Test.Sealed.Run, :delegate)
    tool(:delegate_readings, AshAgent.Test.Readings.Run, :delegate)
    tool(:delegate_reviewed, AshAgent.Test.Delegating.ReviewedRun, :delegate)
  end

  resources do
    resource AshAgent.Test.Clinician do
      define :register_clinician, action: :create
      define :list_clinicians, action: :read
    end

    resource AshAgent.Test.CredentialCheck do
      define :list_checks, action: :read
    end

    resource AshAgent.Test.Invocation do
      define :invoke, action: :invoke, args: [:target, :args]
      define :request_invocation, action: :request
      define :get_invocation, action: :read, get_by: [:id]
      define :claim_invocation, action: :claim
      define :apply_decision, action: :apply_decision
      define :provide_info, action: :provide_info
      define :request_cancel, action: :request_cancel
      define :execute_invocation, action: :execute, args: [:primary_key]
      define :reconcile_invocation, action: :reconcile, args: [:primary_key]
      define :complete_external, action: :complete_external
      define :apply_resolution, action: :apply_resolution
      define :retry_invocation, action: :retry
    end

    resource AshAgent.Test.Referral do
      define :start_referral, action: :draft
      define :list_referrals, action: :read
    end

    resource AshAgent.Test.AgentVersion do
      define :register_agent, action: :register_from_code, args: [:agent]
      define :create_agent_draft, action: :create_draft
      define :revise_agent_draft, action: :revise_draft
      define :publish_agent_version, action: :apply_publish
      define :retire_agent_version, action: :retire
      define :get_agent_version, action: :read, get_by: [:id]
      define :latest_published_agent_version, action: :latest_published, args: [:key]
      define :list_agent_versions, action: :read
    end

    resource AshAgent.Test.Run do
      define :start_run, action: :start, args: [:agent, :input]
      define :get_run, action: :read, get_by: [:id]
      define :claim_step, action: :claim_step
      define :record_step, action: :record_step
      define :recover_run, action: :recover
      define :reserve_budget, action: :reserve
      define :settle_budget, action: :settle
      define :extend_run, action: :extend, args: [:tokens]
      define :request_run_cancel, action: :request_cancel
      define :pause_run, action: :pause
      define :resume_run, action: :resume
      define :decide_run, action: :decide, args: [:decision]
      define :accept_run, action: :accept, args: [:digest]
      define :continue_run, action: :continue, args: [:run_id, :note]
      define :extend_run_envelope, action: :extend_envelope
      define :step_run, action: :step, args: [:primary_key]
    end

    resource AshAgent.Test.Mission do
      define :define_mission, action: :define
      define :revise_mission, action: :revise
      define :approve_mission, action: :approve, args: [:digest]
      define :retire_mission, action: :retire
      define :get_mission, action: :read, get_by: [:id]
    end

    resource AshAgent.Test.CriterionReview do
      define :review_criterion, action: :review
      define :list_criterion_reviews, action: :read
    end

    resource AshAgent.Test.Workspace do
      define :provision_workspace, action: :provision
      define :ready_workspace, action: :mark_ready
      define :fail_workspace, action: :mark_failed
      define :tear_down_workspace, action: :tear_down
      define :list_workspaces, action: :read
    end

    resource AshAgent.Test.ToolCall do
      define :record_tool_call, action: :record
      define :list_tool_calls, action: :read
    end

    resource AshAgent.Test.Checkpoint do
      define :record_checkpoint, action: :record
      define :list_checkpoints, action: :read
    end

    resource AshAgent.Test.Span do
      define :record_span, action: :record
      define :list_spans_of_trace, action: :for_trace, args: [:trace_id]
    end

    resource AshAgent.Test.Evidence do
      define :record_evidence, action: :record
      define :latest_evidence, action: :latest_for_run, args: [:run_id]
    end

    resource AshAgent.Test.Objection do
      define :raise_objection, action: :raise_objection
      define :heed_objection, action: :heed
      define :override_objection, action: :override
      define :list_objections, action: :read
    end

    resource AshAgent.Test.Step do
      define :list_steps, action: :read
    end

    resource AshAgent.Test.Delegating.Run do
      define :start_delegating_run, action: :start, args: [:agent, :input]
    end

    resource AshAgent.Test.Delegating.ReviewedRun do
      define :start_reviewed_run, action: :start, args: [:agent, :input]
    end

    resource AshAgent.Test.Sealed.Run do
      define :start_sealed_run, action: :start, args: [:agent, :input]
    end

    resource AshAgent.Test.Sealed.Step
    resource AshAgent.Test.Sealed.Invocation
    resource AshAgent.Test.Sealed.Plain
    resource AshAgent.Test.Delegating.Step
    resource AshAgent.Test.Readings.Run
    resource AshAgent.Test.Readings.Step
    resource AshAgent.Test.Readings.Invocation
    resource AshAgent.Test.Readings.Task
    resource AshAgent.Test.Delegating.Invocation
    resource AshAgent.Test.Program.Visits
    resource AshAgent.Test.Register

    resource AshAgent.Test.Tenant do
      define :create_tenant, action: :create
      define :get_tenant, action: :read, get_by: [:id]
      define :set_approval_posture, action: :set_approval_posture
    end

    resource AshAgent.Test.GovernedTenant do
      define :create_governed_tenant, action: :create
      define :get_governed_tenant, action: :read, get_by: [:id]
      define :set_governed_posture, action: :set_approval_posture
    end

    resource AshAgent.Test.CodedTenant do
      define :create_coded_tenant, action: :create
      define :get_coded_tenant, action: :read, get_by: [:id]
      define :set_coded_posture, action: :set_approval_posture
    end

    resource AshAgent.Test.Spike.ReferralJob do
      define :enqueue_referral, action: :enqueue, args: [:label]
      define :claim_referral, action: :claim
      define :complete_referral, action: :complete, args: [:epoch]
    end
  end
end

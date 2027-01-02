# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation do
  @moduledoc """
  A Spark fragment for the invocation record: one row for each request to run an action
  that has effects, with a stable key, a keyed digest of its arguments, a lease that
  fences stale workers, and a typed outcome.

  The host includes it on a resource built from its own base and supplies the rest
  (`usage-rules/fragments.md`):

      defmodule MyClinic.Execution.Invocation do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshOban],
          fragments: [AshAgent.Invocation]

        postgres do
          table "invocations"
          repo MyClinic.Repo
        end

        invocation do
          execution_identity MyClinic.ExecutionIdentity
          digest_key MyClinic.InvocationDigestKey
        end

        oban do
          triggers do
            trigger :execute do
              action :execute
              # ... see usage-rules/triggers.md
            end
          end
        end
      end

  ## Lifecycle

  `requested → awaiting_approval → ready → executing → (dispatched) → succeeded | failed |
  outcome_unknown`, plus `rejected`, `stale` and `cancelled`. `request` creates a row
  directly in `awaiting_approval`, `ready` or `rejected`. An approver may ask for more
  information instead of deciding: the row waits in `request_info` until `provide_info`
  returns it to `awaiting_approval`, and nothing but a later approval makes it ready. `succeeded`, `failed`,
  `rejected`, `stale` and `cancelled` are final: no action changes their outcome. Two
  exceptions, both named: `retry` makes a row that `failed` with `:transient` ready
  again, and `complete_external` adds what a late callback said to a final row's
  `evidence` without changing anything else. `outcome_unknown` leaves only through
  reconciliation: a `reconcile_with` lookup, a callback, or a person's resolution.

  Which path a claimed row takes, and what each failure class does, is in
  `AshAgent.Invocation.Executor`, `AshAgent.Invocation.Reconciler` and
  `AshAgent.Invocation.Failure`.

  ## Why it was asked

  A request may carry `reason`: free text, in the requester's own words, saying why they
  ask. Whoever approves the request reads it before deciding. It is recorded on the row
  and is never part of what the request is: no digest covers it (not `args_digest`,
  `target_digest` or `approval_digest`), an approval does not bind it, and `invoke`
  compares requests without it. A repeat request with the same key and different wording
  returns the waiting row with the reason it was first given. Empty or whitespace-only
  text is no reason; text longer than `reason_max_length/0` characters is refused on
  `reason` (`Ash.Error.Action.InvalidArgument` through `invoke`,
  `Ash.Error.Changes.InvalidAttribute` through `request`), and nothing is recorded. It is
  the requester's text, an agent's as often as a person's: anything that renders it must
  escape it, and nothing may read it as an instruction or a decision.

  ## Actions

    * `invoke` (generic): the entry point. Reads by key; the same key with the same
      target, arguments, principal and parent returns the existing row, and the same key
      with anything different is an `AshAgent.Invocation.IdempotencyConflict`. Otherwise
      it calls `request`. Concurrent callers that both miss the read collide on the key's
      identity; the loser reads again and applies the same comparison. It never upserts.
    * `request` (create): resolves and checks the target (`AshAgent.Invocation.Target`),
      derives the principal (`c:AshAgent.ExecutionIdentity.principal_for/2`) and lineage,
      snapshots the effects declaration, digests the target and the arguments, captures
      the subject's `version_number`, and routes the row: `rejected` when the arguments
      do not fit the target, name a record the caller cannot read, or — a live request,
      checked as its principal — are refused by the action or not permitted to it, with
      the per-field errors as `rejection_details`; `awaiting_approval` when the declaration asks for an
      approval, `ready` otherwise. A ready row's `:execute` job is enqueued in the same
      transaction.
    * `claim` (update): `ready → executing`, or takes over an `executing` row whose lease
      has expired when its target writes only to this application. Takes the next lease
      epoch under `optimistic_lock(:lease_epoch)`, so of two claims from one reading one
      wins. A row whose target is declared differently now from when it was requested
      (its `target_digest` no longer matches), or whose approval no longer holds
      (`AshAgent.Invocation.Approval`), becomes `stale` instead, and nothing runs; or
      `outcome_unknown`, for reconciliation, when an earlier attempt of it may have
      reached outside. An expired lease is taken over only while attempts are left. The
      claim stores the digest of a secret it hands the executor alone
      (`lease_token_digest`), which a governed target asks for.
    * `succeed` and `fail` (updates): complete a claimed row, filtered on the epoch the
      worker claimed with. A worker whose lease was taken over matches no row, gets
      `Ash.Error.Changes.StaleRecord`, and its transaction rolls back.
    * `apply_decision` (update): applies an approval's outcome to an `awaiting_approval`
      row: `ready`, `rejected`, `stale`, or `request_info` when the approver asked the
      requester for more information. The outcome arrives as an argument, set by the
      caller or by a change the host attaches to the action. An approval makes the row
      ready only while it still binds the request: `request` records what it binds
      (`authorization_details` and their `approval_digest`, RFC 9396 and RFC 8785) and
      when it expires, and a changed subject, a changed target or an expired approval
      makes the row `stale` instead. Which person may decide is the approval posture in
      force (`AshAgent.Approval.Posture`, answered by `AshAgent.Approval.Authority`); an
      approved row records what its approval rested on as `approval_basis`, and a
      self-approval the posture no longer allows makes the row `stale` with
      `error_code: "approved_by_requester"`, at the decision and again at every claim.
    * `provide_info` (update): returns a `request_info` row to `awaiting_approval` once
      the requester has answered, with a new approval window from the declaration's
      `approval_expires_in`. What is approved does not change: an amendment is a new
      request.
    * `request_cancel` (update): cancels a row that has not started; on a row that is
      executing it only records the request. A `ready` row an earlier attempt of which
      may have reached outside is not cancelled as though nothing ran: its outcome
      becomes unknown, for reconciliation.
    * `renew_lease` (update, filtered on the claimed epoch): a worker whose outside call is
      still out extends its own lease, so the row is not taken for one whose worker died.
      It starts no attempt and changes nothing else.
    * `execute` (generic, no transaction): the `:execute` trigger's action. Claims, builds
      the executing actor afresh, runs the target and completes under the fence; see
      `AshAgent.Invocation.Executor`.
    * `defer`, `dispatch`, `mark_outcome_unknown` and `mark_stale` (updates, filtered on
      the claimed epoch): the other ways a claimed row ends an attempt. `defer` makes it
      `ready` again after a backoff (a transient failure); `dispatch` records that the
      work was handed on and waits, with no lease, until `deadline_at`;
      `mark_outcome_unknown` records that the effect may have happened and its
      acknowledgement was lost; `mark_stale` records that the subject changed between
      the claim and the target's read of it, so nothing ran.
    * `reconcile` (generic, no transaction): the `:reconcile` trigger's action. Settles a
      row whose lease expired, whose dispatch deadline passed or whose outcome is
      unknown; see `AshAgent.Invocation.Reconciler`.
    * `requeue` (update): makes an `executing` row whose lease expired `ready` again,
      only when running its target again cannot repeat its effect.
    * `complete_external` (update): records the outcome of a `dispatched` or
      `outcome_unknown` row from outside: a callback, or a `reconcile_with` lookup, with
      what the work came back with as `result` when it succeeded. On a final row it
      records the callback in `evidence` and changes nothing else.
    * `request_resolution` and `apply_resolution` (updates): ask a person to settle an
      `outcome_unknown` row, and apply what they decided: `:succeeded`, `:failed` or
      `:retry`. As with `apply_decision`, the outcome arrives as an argument, set by a
      change the host attaches.
    * `retry` (update): makes a row that `failed` with `:transient` `ready` again, with
      the same key and arguments.
    * `simulate` (update): answers a ready row of a run that is not live from the run's
      fixtures, without running its target; see below.

  ## Invocations of a run that is not live

  A host that names its run resource (`run` in the `invocation` section) gives each of a
  run's tool calls the run's `mode`. A row whose mode is `:eval` or `:shadow` is never
  claimed unless its target is a read that does not reach outside (`read_only` and not
  `open_world` in its effects snapshot), which runs as usual. Any other target never
  runs: `request` makes the row `ready` even when its declaration asks for an approval
  (`approval_mode` still records that it would have), and the executor answers it with
  `simulate`, from the run's `fixtures` for that target: `succeeded` with the fixture as
  `result` and `simulated: true`, or `failed` (`:permanent`, `"no_fixture"`) when the
  run has none. No lease is taken and nothing outside is called, so what such a run would
  have done is a query over its invocations.

  Fencing uses a filter on the update and `optimistic_lock`, never an atomic update, so
  it works on hosts whose audit wrapper refuses atomics.

  ## What the fragment does not declare

  Tenancy, ownership, policies, triggers, relationships to host resources, encryption
  and the `postgres` block. `args`, `result` and `rejection_details` are marked
  `sensitive?`; a host that encrypts content at rest seals them. The actions that write
  them accept them, so a host can encrypt each with `ash_cloak`, which turns an accepted
  attribute into an argument it encrypts.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshStateMachine, AshAgent.Invocation.Dsl]

  @failure_classes [:rejected, :denied, :business, :transient, :permanent, :timeout, :budget]

  @open [
    :requested,
    :awaiting_approval,
    :request_info,
    :ready,
    :executing,
    :dispatched,
    :outcome_unknown
  ]

  @reason_max_length 1_000

  @doc false
  def failure_classes, do: @failure_classes

  @doc "The longest `reason` a request may carry, in characters."
  @spec reason_max_length() :: pos_integer()
  def reason_max_length, do: @reason_max_length

  @doc """
  The statuses of a row that has not ended: one that may still run, or whose outcome is
  not yet known.
  """
  @spec open_statuses() :: [atom()]
  def open_statuses, do: @open

  state_machine do
    state_attribute :status
    initial_states [:requested, :awaiting_approval, :ready, :rejected]
    default_initial_state :requested
    extra_states [:dispatched, :outcome_unknown]

    transitions do
      transition :apply_decision,
        from: :awaiting_approval,
        to: [:ready, :rejected, :stale, :request_info]

      transition :provide_info, from: :request_info, to: :awaiting_approval
      transition :claim, from: [:ready, :executing], to: [:executing, :stale, :outcome_unknown]
      transition :succeed, from: :executing, to: :succeeded
      transition :fail, from: :executing, to: :failed
      transition :defer, from: :executing, to: :ready
      transition :dispatch, from: :executing, to: :dispatched
      transition :mark_outcome_unknown, from: [:executing, :dispatched], to: :outcome_unknown
      transition :mark_stale, from: :executing, to: :stale
      transition :requeue, from: :executing, to: :ready

      transition :complete_external,
        from: [:dispatched, :outcome_unknown],
        to: [:succeeded, :failed]

      transition :apply_resolution, from: :outcome_unknown, to: [:succeeded, :failed, :ready]
      transition :retry, from: :failed, to: :ready
      transition :simulate, from: :ready, to: [:succeeded, :failed]

      transition :request_cancel,
        from: [:requested, :awaiting_approval, :request_info, :ready],
        to: [:cancelled, :outcome_unknown]
    end
  end

  changes do
    change AshAgent.Sealed.NameErrors, on: [:create, :update, :destroy]
  end

  actions do
    defaults [:read]

    action :invoke, :struct do
      description """
      Request an action through its governed invocation, or get back the one already
      requested with this key.
      """

      argument :target, :string, allow_nil?: false
      argument :args, :map, allow_nil?: false, default: %{}, sensitive?: true

      argument :key, :string do
        description "The request's stable key. Omitted, a fresh one is used."
        constraints max_length: 512
      end

      argument :parent, :map do
        description """
        The work this request belongs to: `invocation_id`, `run_id` (with `step_seq` and
        `tool_call_id`), or `process_instance_id` (with `process_node_id`).
        """
      end

      argument :reason, :string do
        description """
        Why the request is made, in the requester's words, for whoever approves it. Not
        part of the request's identity: a repeat request keeps the first reason.
        """

        constraints max_length: @reason_max_length, trim?: true, allow_empty?: false
      end

      run AshAgent.Invocation.Actions.Invoke
    end

    create :request do
      description "Record a request to run a target, checked and routed but not run."
      # `rejection_details` is accepted only so a host that encrypts it at rest (an
      # `ash_cloak` attribute becomes an argument of the actions that accept it) has
      # somewhere for the request's own refusal to go. A caller's value is discarded
      # (`AshAgent.Invocation.Changes.Request`).
      accept [:target, :args, :invocation_key, :rejection_details, :reason]

      argument :parent, :map

      change AshAgent.Invocation.Changes.Request
    end

    update :claim do
      description "Take the lease on a ready row, or on one whose lease has expired."
      accept []
      require_atomic? false

      argument :lease_for, :integer do
        description "How long the lease lasts, in milliseconds."
        allow_nil? false
        default 300_000
        constraints min: 0
      end

      argument :lease_token_digest, :string do
        description """
        SHA-256 of the secret the claiming executor alone holds for this claim
        (`AshAgent.Invocation.Executor.claim/3`), which a governed target asks for.
        """
      end

      change filter(expr(status in [:ready, :executing]))
      change optimistic_lock(:lease_epoch)
      change AshAgent.Invocation.Changes.Claim
    end

    update :succeed do
      description "Record that the claimed work happened. Refused unless `epoch` still holds the lease."
      accept [:result]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change transition_state(:succeeded)
      change set_attribute(:lease_expires_at, nil)
      change set_attribute(:failure_class, nil)
      change set_attribute(:error_code, nil)
    end

    update :fail do
      description "Record that the claimed work failed. Refused unless `epoch` still holds the lease."
      accept [:failure_class, :error_code, :rejection_details]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      validate present(:failure_class)
      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change transition_state(:failed)
      change set_attribute(:lease_expires_at, nil)
    end

    update :defer do
      description """
      Make a claimed row whose attempt failed transiently ready again at `retry_at`.
      Refused unless `epoch` still holds the lease.
      """

      accept [:error_code]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false
      argument :retry_at, :utc_datetime_usec, allow_nil?: false

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change transition_state(:ready)
      change set_attribute(:lease_expires_at, nil)
      change set_attribute(:next_attempt_at, arg(:retry_at))
      change set_attribute(:failure_class, :transient)
    end

    update :dispatch do
      description """
      Record that the claimed work was handed on and its outcome comes later, by
      `deadline_at`. Refused unless `epoch` still holds the lease.
      """

      accept []
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false
      argument :effect_ref, :string, allow_nil?: false, constraints: [max_length: 512]
      argument :effect_system, :string, constraints: [max_length: 256]
      argument :deadline_at, :utc_datetime_usec, allow_nil?: false

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change transition_state(:dispatched)
      change set_attribute(:lease_expires_at, nil)
      change set_attribute(:effect_ref, arg(:effect_ref))
      change set_attribute(:effect_system, arg(:effect_system))
      change set_attribute(:deadline_at, arg(:deadline_at))
    end

    update :mark_outcome_unknown do
      description """
      Record that the effect may have happened and its acknowledgement was lost. Refused
      unless `epoch` is the row's epoch.
      """

      accept [:error_code, :failure_class]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      change filter(expr(status in [:executing, :dispatched] and lease_epoch == ^arg(:epoch)))

      change transition_state(:outcome_unknown)
      change set_attribute(:lease_expires_at, nil)
      change AshAgent.Invocation.Changes.EnqueueReconcile
    end

    update :mark_stale do
      description """
      Record that what a claimed row was allowed on no longer holds, found before its
      target ran: its subject changed, or its run's mission is no longer approved. Nothing
      ran. Refused unless `epoch` still holds the lease.
      """

      accept [:error_code]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change transition_state(:stale)
      change set_attribute(:lease_expires_at, nil)
    end

    update :renew_lease do
      description """
      Extend the lease of a row whose worker is still making its call. Refused unless
      `epoch` still holds the lease.
      """

      accept []
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false
      argument :lease_for, :integer, allow_nil?: false, constraints: [min: 1]

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change AshAgent.Invocation.Changes.RenewLease
    end

    update :requeue do
      description """
      Make an executing row whose lease expired ready again, when running its target
      again cannot repeat its effect.
      """

      accept []
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      change filter(expr(status == :executing and lease_epoch == ^arg(:epoch)))
      change AshAgent.Invocation.Changes.Requeue
    end

    update :complete_external do
      description """
      Record the outcome of work done outside: a callback, or a `reconcile_with` lookup.
      A callback for a row that is already final is kept as evidence and changes nothing
      else. `result` is what the work came back with (a person's answer, say): recorded
      on a row that succeeds, ignored otherwise.
      """

      accept [:result]
      require_atomic? false

      argument :outcome, :atom, allow_nil?: false, constraints: [one_of: [:succeeded, :failed]]

      argument :via, :string do
        description "How the outcome was learned: callback, reconcile_with or deadline."
        allow_nil? false
        constraints max_length: 64
      end

      argument :effect_ref, :string, constraints: [max_length: 512]
      argument :effect_system, :string, constraints: [max_length: 256]

      argument :failure_class, :atom do
        description "The class a failed outcome is recorded with. Default `:permanent`."
        constraints one_of: @failure_classes
      end

      argument :error_code, :string, constraints: [max_length: 256]

      change AshAgent.Invocation.Changes.CompleteExternal
    end

    update :request_resolution do
      description "Ask a person to settle a row whose outcome is unknown."
      accept []
      require_atomic? false

      change filter(expr(status == :outcome_unknown and is_nil(resolution_requested_at)))
      change set_attribute(:resolution_requested_at, &DateTime.utc_now/0)
    end

    update :apply_resolution do
      description "Apply a person's resolution to a row whose outcome was unknown."
      accept []
      require_atomic? false

      argument :outcome, :atom do
        description """
        `:succeeded` (the effect happened), `:failed` (it did not, and should not be
        tried again) or `:retry` (it did not; run it again). Supplied by the caller, or
        set by a change the host attaches to this action. With no outcome the update is
        refused.
        """

        constraints one_of: [:succeeded, :failed, :retry]
      end

      argument :decided_by_id, :uuid

      change filter(expr(status == :outcome_unknown and not is_nil(resolution_requested_at)))

      change AshAgent.Invocation.Changes.ApplyResolution
    end

    update :retry do
      description "Make a row that failed transiently ready again, with the same key and arguments."
      accept []
      require_atomic? false

      change filter(expr(status == :failed and failure_class == :transient))
      change transition_state(:ready)
      change set_attribute(:next_attempt_at, nil)
      change set_attribute(:failure_class, nil)
      change set_attribute(:error_code, nil)
      change AshAgent.Invocation.Changes.EnqueueExecute
    end

    update :apply_decision do
      description "Apply an approval's outcome to a row awaiting one."
      accept []
      require_atomic? false

      argument :outcome, :atom do
        description """
        `:approved`, `:rejected`, `:stale` or `:request_info` (the approver asked the
        requester for more information). Supplied by the caller, or set by a change the
        host attaches to this action. With no outcome the update is refused.
        """

        constraints one_of: [:approved, :rejected, :stale, :request_info]
      end

      argument :decided_by_id, :uuid

      change filter(expr(status == :awaiting_approval))
      change AshAgent.Invocation.Changes.ApplyDecision
    end

    update :provide_info do
      description """
      Return a row whose approver asked for more information to its approver, once the
      requester has answered.
      """

      accept []
      require_atomic? false

      change filter(expr(status == :request_info))
      change AshAgent.Invocation.Changes.ProvideInfo
    end

    update :simulate do
      description """
      Answer a ready row of a run that is not live from the run's fixture for its target,
      given as `result`, without running it: `succeeded` with it, or `failed` when there
      is none. A `refusal` (the provide seam's `NotProvided`, as `need` and `target`)
      answers `failed` / `:denied` / `"not_provided"` instead: the declared need has no
      provider outside `:live` (ADR 0101).
      """

      accept [:result]

      argument :refusal, :map do
        description "The provide seam's refusal, as `%{need: atom, target: string}`."
      end

      require_atomic? false

      change filter(expr(status == :ready and mode != :live))
      change AshAgent.Invocation.Changes.Simulate
    end

    update :request_cancel do
      description "Cancel a row that has not started; mark one that is executing."
      accept []
      require_atomic? false

      change AshAgent.Invocation.Changes.RequestCancel
    end

    action :execute, :atom do
      description "Claim a ready row, run its target as its principal, and record the outcome."

      constraints one_of: AshAgent.Invocation.Executor.outcomes()

      transaction? false

      argument :primary_key, :map, allow_nil?: false

      run AshAgent.Invocation.Actions.Execute
    end

    action :reconcile, :atom do
      description """
      Settle a row whose lease expired, whose dispatch deadline passed, or whose outcome
      is unknown.
      """

      constraints one_of: AshAgent.Invocation.Reconciler.outcomes()
      transaction? false

      argument :primary_key, :map, allow_nil?: false

      run AshAgent.Invocation.Actions.Reconcile
    end
  end

  attributes do
    uuid_primary_key :id

    # --- identity ---

    attribute :invocation_key, :string do
      allow_nil? false
      public? true
      constraints max_length: 512
      description "The request's stable logical key, unique per tenant."
    end

    attribute :kind, :atom do
      allow_nil? false
      public? true
      default :direct
      constraints one_of: [:tool_call, :process_task, :integration, :external_worker, :direct]
      description "What kind of caller asked."
    end

    attribute :mode, :atom do
      allow_nil? false
      public? true
      default :live
      constraints one_of: [:live, :shadow, :eval]
      description "Whether the target really runs (`:live`) or only fixtures do."
    end

    # --- target ---

    attribute :target, :string do
      allow_nil? false
      public? true
      constraints max_length: 512
      description "The action requested, as `\"Resource.Module.action\"`."
    end

    attribute :target_digest, :string do
      public? true
      description "SHA-256 of the target's input schema and effects declaration when requested."
    end

    attribute :effects, :map do
      public? true

      description "The target's effects declaration when requested (`AshAgent.Effects.Effect.to_map/1`)."
    end

    # --- payload ---

    attribute :args, :map do
      public? true
      sensitive? true
      description "The arguments requested. Never changed after the request."
    end

    attribute :args_digest, :string do
      public? true
      description "HMAC-SHA256 of the arguments' canonical JSON under the host's digest key."
    end

    attribute :reason, :string do
      public? true
      constraints max_length: @reason_max_length, trim?: true, allow_empty?: false

      description """
      Why the request was made, in the requester's words, for whoever approves it. Never
      digested and never bound by an approval; the requester's text, to be escaped
      wherever it is shown.
      """
    end

    attribute :preconditions, {:array, :map} do
      allow_nil? false
      public? true
      default []
      description "Records the request depends on, with the `version_number` each had."
    end

    # --- who ---

    attribute :executing_principal, :map do
      public? true

      constraints fields: [
                    type: [
                      type: :atom,
                      allow_nil?: false,
                      constraints: [one_of: [:person, :automation]]
                    ],
                    id: [type: :string, allow_nil?: false],
                    on_behalf_of: [type: :string, allow_nil?: true],
                    agent: [type: :string, allow_nil?: true]
                  ]

      description """
      Who the target runs as: a person, or a named automation principal with the person
      it acts for and the agent it runs for (`AshAgent.ExecutionIdentity`).
      """
    end

    attribute :delegation, :map do
      public? true

      description """
      The executing principal in RFC 8693's nested `act` shape
      (`AshAgent.ExecutionIdentity.delegation/1`). Informational.
      """
    end

    # --- lineage ---

    attribute :run_id, :uuid, public?: true
    attribute :step_seq, :integer, public?: true
    attribute :tool_call_id, :string, public?: true
    attribute :process_instance_id, :uuid, public?: true
    attribute :process_node_id, :string, public?: true
    attribute :parent_invocation_id, :uuid, public?: true
    attribute :rerun_of_id, :uuid, public?: true
    attribute :release_manifest_id, :uuid, public?: true
    attribute :correlation_id, :string, public?: true
    attribute :traceparent, :string, public?: true

    # --- approval ---

    attribute :approval_mode, :atom do
      allow_nil? false
      public? true
      default :none
      constraints one_of: [:none, :confirm, :four_eyes]
    end

    attribute :approval_task_id, :uuid, public?: true

    attribute :approval_digest, :string do
      public? true
      description "SHA-256 of the canonical JSON of what was granted (`authorization_details`)."
    end

    attribute :authorization_details, {:array, :map} do
      public? true
      description "What an approval grants, in RFC 9396's `authorization_details` shape."
    end

    attribute :approved_by_id, :uuid, public?: true

    attribute :approval_basis, AshAgent.Approval.Basis do
      public? true

      description """
      What the approval rested on: the declaration (`:confirm`, `:four_eyes`) or the
      posture (`:small_team`, `:implementation`). Set when a decision is applied;
      `AshAgent.Approval.Posture.basis/3` computes it from the posture and the approver.
      An old row may hold a value of the past, which is read and never written
      (`AshAgent.Approval.Basis`).
      """
    end

    attribute :approval_expires_at, :utc_datetime_usec, public?: true

    # --- lease ---

    attribute :lease_epoch, :integer do
      allow_nil? false
      public? true
      default 0
      description "Incremented by every claim. A completion must name the epoch it claimed with."
    end

    attribute :lease_expires_at, :utc_datetime_usec, public?: true

    attribute :lease_token_digest, :string do
      sensitive? true

      description """
      SHA-256 of the secret the executor that holds the lease was given at its claim. A
      governed target runs only for a caller that presents the secret
      (`AshAgent.Validations.Governed`); it never leaves the executor.
      """
    end

    attribute :attempt_count, :integer do
      allow_nil? false
      public? true
      default 0
    end

    attribute :next_attempt_at, :utc_datetime_usec, public?: true
    attribute :deadline_at, :utc_datetime_usec, public?: true
    attribute :cancel_requested_at, :utc_datetime_usec, public?: true

    # --- outcome ---

    attribute :failure_class, :atom do
      public? true
      constraints one_of: @failure_classes
    end

    attribute :error_code, :string do
      public? true
      constraints max_length: 256
    end

    attribute :rejection_details, :map do
      public? true
      sensitive? true

      description """
      Why the request was refused, in words. When it refused itself: one entry per input
      the pre-check found at fault (`path`, `message`, and `did_you_mean` for an unknown
      input). When a business rule of its target refused it with a reason
      (`AshAgent.BusinessError`): one entry with its `message`. `error_code` says which
      refusal it was and quotes none of this.
      Sealed like `args` by a host that encrypts content at rest.
      """
    end

    attribute :result, :map do
      public? true
      sensitive? true

      description "What the target returned: the record it touched, or the value of a generic action."
    end

    attribute :simulated, :boolean do
      allow_nil? false
      public? true
      default false

      description """
      True when `result` is a fixture: the row belongs to a run that is not live, and its
      target never ran.
      """
    end

    attribute :effect_system, :string, public?: true
    attribute :effect_ref, :string, public?: true
    attribute :effect_observed_at, :utc_datetime_usec, public?: true

    attribute :reconciled_via, :string do
      public? true

      description "How an outside outcome was learned: callback, reconcile_with, deadline or operator."
    end

    # --- resolution ---

    attribute :resolution_requested_at, :utc_datetime_usec do
      public? true
      description "When a person was asked to settle this row's unknown outcome."
    end

    attribute :resolved_by_id, :uuid do
      public? true
      description "The person who settled this row's unknown outcome."
    end

    attribute :evidence, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description """
      What was learned about the outside effect after the outcome was recorded, such as
      a late callback. Never changes the outcome.
      """
    end
  end

  identities do
    identity :unique_key, [:invocation_key]
    identity :unique_effect, [:effect_system, :effect_ref]
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run do
  @moduledoc """
  A Spark fragment for a durable agent run: one row per run of an agent version, which
  is its own checkpoint. A run is rows and a trigger, not a process: each step is one
  job that claims the run, makes one model call with no transaction open, and records
  what came back under the lease it claimed. A worker that dies loses at most the call
  it was making; the next job carries on from the journal.

      defmodule MyClinic.Execution.Run do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          extensions: [AshOban],
          fragments: [AshAgent.Run]

        postgres do
          table "agent_runs"
          repo MyClinic.Repo
        end

        run do
          agent_version MyClinic.Execution.AgentVersion
          step MyClinic.Execution.Step
          invocation MyClinic.Execution.Invocation
          runtime MyClinic.AgentRuntime
        end

        oban do
          triggers do
            trigger :step do
              action :step
              # ... see usage-rules/triggers.md
            end
          end
        end
      end

  ## Lifecycle

  `queued → running → (waiting) → … → completed | failed | cancelled`. `completed`,
  `failed` and `cancelled` are final. A `waiting` run says what it waits for in
  `blocked_on`: `:tools` (its tool calls' invocations), `:budget` (its token budget is
  spent), `:limit` (its step or tool-call limit, or a meter of its mission's envelope, is
  reached), `:review` (a person decides its answer: see "A run under a mission") or
  `:needs_person` (its host parked it for a person: see "A parked run"). A run waiting on its
  budget stays until its host extends it (`extend`); one waiting on a limit stays until
  its host lifts it.

  ## One step

  The `:step` trigger's action, `step` (`AshAgent.Run.Stepper`):

    1. **Claim** (`claim_step`, its own transaction): takes the next lease epoch under
       `optimistic_lock(:lease_epoch)`, so of two jobs for one run one claims and the
       other ends before any model call. The claim checks the run's deadline, its
       limits and budget, and that the pinned version has not drifted
       (`AshAgent.AgentVersion.Definition.check_pinned/1`): a drifted version fails the
       run with `error_code: "definition_drift"`.
    2. **Rebuild**: the executing actor afresh (`c:AshAgent.ExecutionIdentity.actor_for/1`
       with the run row), the conversation from the journal, the tools the version
       offers that the actor may use, and their fingerprint.
    3. **Tool results**: a model turn whose calls have no result yet gets them, from
       each call's invocation when it has finished; an in-loop read is run again. While
       any invocation has not finished, the run waits for it, and no model call is made.
    4. **Model call**, outside any transaction: the step first holds what is left of
       the token budget (`reserve`, `AshAgent.Run.Budget`), and waits on its budget when
       nothing is; then ash_ai's tool loop, once, with the host's model
       (`AshAgent.Runtime`). After the call, `settle` releases the hold and adds the
       tokens it used to `budget_spent`. In-loop reads (Ash `:read` actions that do not
       reach outside) run in the loop as the executing actor; every other call stops the
       loop. Each message the loop adds is recorded as it arrives, under the fence.
    5. **Record** (`record_step`, fenced on the epoch): the calls the loop stopped for
       become invocations (`invoke`, keyed `run:<run id>:<step seq>:<tool call id>`, as
       the person who started the run), and the run waits for them; a loop that ran
       reads and was stopped by its iteration limit is queued for the next step; a
       final answer is cast to the version's `output_type` and completes the run. An
       answer that does not cast gets a repair turn, up to the version's `max_repairs`,
       after which the run fails as `:rejected`. A turn with no text and no tool call is not
       an answer: the call is made again on the same budget, and past it the run fails as
       `:rejected` with `"empty_turn"`.

  A tool call that is not an in-loop read never runs in the loop: its effect runs once,
  as an invocation, and a step repeated after a worker died reads the invocation's
  recorded result rather than calling anything again.

  ## Actions

    * `start` (create): pins the agent's latest published version, asks the host who
      the run executes as (`c:AshAgent.ExecutionIdentity.run_principal/3`, which also
      decides whether the actor may start that agent), sets the deadline and token
      budget from the version's limits, and enqueues the first step. A run may name the
      record it is about (`subject_type`, `subject_id`): the actor must be able to read
      it, and the record is left in the changeset context (`ash_agent.subject`) for the
      host's own changes, as an invocation's subject is (see
      `AshAgent.Run.Changes.Start`).
    * `continue` (create): a person carries on from a run that completed or failed, with a
      note as its next turn, in a new run ("Continuing a run that ended", below).
    * `claim_step`, `record_step`: the step's own writes, above.
    * `step` (generic, no transaction): the `:step` trigger's action.
    * `reserve`, `settle` (update): the budget's writes, under
      `optimistic_lock(:budget_lock)` (`AshAgent.Run.Budget`).
    * `extend` (update): raises the token budget; a run waiting on it is queued again.
      Who may extend a run is the host's policy.
    * `recover` (update): queues again a `running` run whose lease expired: its worker
      died, or its model call failed.
    * `decide` (update): a person accepts, repairs or rejects a run waiting on `:review`.
    * `accept` (update): a person accepts what a completed run did, bound to a digest of what
      they read ("Accepting a run that completed", below).
    * `extend_envelope` (update): raises a mission run's envelope meters; a run waiting on one is
      queued again.
    * `pause`, `resume` (update): a person holds an unfinished run, and lets it go on. A
      paused run claims no step ("A paused run", below). `resume` also lets a parked run go
      on, and may carry the person's `note` ("A parked run", below).
    * `request_cancel` (update): cancels a run that has not finished. Its tool calls'
      invocations that have not started are cancelled with it; one that is executing
      keeps running and records the request. Nothing done is undone.

  ## A paused run

  `pause` sets `paused_at` on a run that has not finished, and `resume` clears it. While it
  is set the run claims no step: `needs_step` is false, so no trigger, sweep or wake-up
  finds it, and `claim_step`'s own update is filtered on it, so a claim racing a pause
  takes the step before the pause or not at all. The status is untouched, so everything
  else goes on as it would:

    * a step that was already claimed is finished and recorded. Its model call is made and
      paid for; what it leaves to do waits;
    * the run's tool calls are not held. One that was asked for before the pause, or by the
      step in flight, is approved, run or refused as ever, and its result waits for the run;
    * a worker that died is recovered: the run is queued again, and still paused;
    * the deadline keeps running, as the version or the mission set it. A run resumed past
      it fails as `:timeout` at its next claim;
    * extending its budget or its envelope, deciding its review and cancelling it are all
      possible, and none of them resumes it.

  Both are for a person acting as themselves (`AshAgent.Mission.Person`): an automation
  principal, or a call from inside an agent's work, is refused. Who may is the host's
  policy. Pausing a paused run, resuming a run that is not paused, and either on a finished
  run are refused and change nothing, so `paused_at` is when it was first paused.

  ## A parked run

  A host's `c:AshAgent.Runtime.prepare_messages/2` may answer `{:park, blocked_on, reason}`
  when the run has stopped making progress and a person could put it right (a missing
  dependency, a scope the task needs widened, a test that cannot run). `blocked_on` is one of
  `park_reasons/0`. The step ends before any model call, so nothing is in flight: the run goes
  `waiting` on `blocked_on`, with `reason` in `blocked_reason` and the time in `parked_at`, its
  lease is released, and `park_count` counts the park. It claims no step until a person
  resumes it: nothing wakes it, and a claim that finds it is refused.

    * `reason` is a string, or an `AshAgent.Run.Park`: the kind of help the run needs, the
      detail and references to evidence, which the run keeps in `park_kind`, `blocked_reason`
      and `park_evidence`. With a string the other two are nil. Either is a claim for a person
      to read, perhaps in a model's words: it widens no scope, changes no verdict, resumes
      nothing, and is not put in the conversation.
    * `resume` lets it go on: it is `queued` again, and `blocked_on`, `blocked_reason`,
      `park_kind`, `park_evidence` and `parked_at` are cleared. With a `note`, the note is the
      next user turn of the conversation, as a reviewer's `decide :repair` note is.
    * The time it spent parked does not count against its deadline: `resume` moves
      `deadline_at` on by it.
    * A run that comes back to the same place parks again. Past the `run` section's
      `max_parks` (3 unless the host sets it) a park fails the run as `:permanent` with
      `"park_limit"` and keeps the reason in `blocked_reason`. A run started by another run
      (`AshAgent.Delegation`) is not parked: it
      fails as `:permanent` with `"park_in_child"`, and the run that started it reads that.
    * `person_held/0` lists what a person, and only a person, takes a run off (`:review` and the
      park reasons), so a host's own sweep that fails waiting runs past their deadline can leave
      them alone.

  `resume` with a note is refused on a run that is under way (`running`), or that waits on its
  tool calls, where the note would come between a call and its result, or on review, where a
  reviewer's note goes through `decide :repair`. A note on a paused run that waits on anything
  else is appended and leaves it waiting. A resume read before a later park is refused as a
  stale record: it is filtered on the `park_count` it read.

  `request_cancel` clears `blocked_reason`, `park_kind`, `park_evidence` and `parked_at` with
  `blocked_on`. A host action of its own that ends a parked run (a deadline sweep, say) clears
  them too, or the row still describes a park.

  ## How a run is doing

  `AshAgent.Run.Reading` reads a run and its children from what is recorded: the last sign of
  progress, how long it has been silent, and whether it is moving, thinking, waiting on a
  person, stalled or paused, with its reasons. `claims_since_turn` is recorded for it: a run
  that is claimed again and again and never records a turn looks well at every one of them.

  ## A run under a mission

  A run started with `mission_id` works under an approved `AshAgent.Mission` (the host names
  its mission resource in the `run` section): it pins the mission's version, records its
  `criteria_lock`, and spends its envelope's meters (`envelope`, against
  `prompt_tokens_used` less `cached_prompt_tokens_used`, `output_tokens_used` and
  `tool_call_count`) beside its version's limits. It is done when its done-condition says so, not when its answer casts
  (`AshAgent.Mission.DoneCondition`, routed by `AshAgent.Run.Stepper`); the verdict is
  recorded in `verdict`. A person decides a run waiting on `:review` with `decide`; a host
  raises a spent meter with `extend_envelope`. A run without a mission behaves as below.

  ## Continuing a run that ended

  `completed` and `failed` are final, and stay so. A person who reads what a run did and finds
  a flaw its checks missed (a weak test, a value written in where it should be worked out, a
  case left out) continues it: `continue` starts a new run that carries on from it
  (`AshAgent.Run.Changes.Continue`), and returns it.

      MyClinic.Execution.continue_run!(run.id, "The check ignores expired licences: cover them.",
        actor: nurse)

  The new run names the one it continues in `continued_from_id`. It is pinned to the same
  version and works under the same mission, about the same subject, with the same variables
  and mode. Its journal is the ended run's conversation followed by the person's note; a call
  the ended run made and never read is answered first, with its invocation's result when it has
  finished. Its counters are its own, as for any run: its `repair_count` starts at 0, so a run
  its done-condition failed (`"criteria_not_met"`) gets its version's repair turns again, and
  its `park_count` starts at 0, so one that failed as `"park_limit"` may be parked again. Its
  answer is judged by the same done-condition as any run's, and it has its own lineage events,
  verdict and children. The run it continues is not written: its status, answer, verdict,
  journal and events stand.

  Only a run that `completed` or `failed` is continued, by a person acting as themselves, and
  only once (identity `continued_once`): a second submit, or two people acting at once, start
  one run, not two working on the same subject. To carry on again, continue the latest
  continuation. Each continuation is a person's act, and under a mission it draws on the
  mission's envelope like any start. A run still under way is refused (one waiting on review is
  decided with `decide`, a paused or parked one resumed), as is a cancelled one and one another run
  started (`AshAgent.Delegation`: continue the run that started it). Who may continue which run
  is the host's policy; the run continued is read as the actor, and so is everything copied
  from it, the report of a run it delegated to included: a person who may not read one of its
  steps is refused.

  ## Accepting a run that completed

  A run its done-condition finds `met` completes with no person having read what it did. A
  person who has read it records that with `accept`, and a host that must not go on without one
  (one that merges what the run changed, say) checks for the record:

      MyClinic.Execution.accept_run!(run, digest, actor: nurse)

  `digest` names what the person read: the host computes it, over the change the run made, and
  compares `accepted_digest` with the digest of what it is about to use. It is required, and the
  package does not interpret it: it has no account of its own of what the person read, so it
  stores the digest the caller sends and compares it with nothing. An `accepted_digest` is the
  caller's word until the host compares it. Compute it on the server, from what was shown, and
  never take one a browser or a client sent. The run records `accepted_digest`, `accepted_by` (the
  person's principal, with string keys) and `accepted_at`, together or not at all. There is only
  one decision to record, so a run with an `accepted_at` is accepted and one without is not.

    * Only a person acting as themselves accepts (`AshAgent.Mission.Person`), as for `decide`.
      Who may is the host's policy.
    * Only a `completed` run is accepted. One waiting on `:review` is decided with `decide`
      first. `decide :accept` completes a run and is not this record: it names no digest.
    * A run whose `input`, steps or `output` can no longer be read, because the host sealed
      them and their key is gone, is refused: nobody can have read what they accept.
    * It is recorded once. A second acceptance is refused, of the same digest or another, by the
      same person or another, and so is the later of two at once; no action changes or clears
      it. A caller that may ask twice reads `accepted_digest` first. Work that changed since is
      another run's (`continue`), which starts with no acceptance of its own.
    * It moves nothing: the run's status, answer, verdict and journal stand, no step is queued
      and no event is emitted.

  `verdict` is never this record, whatever it says. It is what the checks answered, or what a
  person decided on a run under review.

  ## Runs that cause no effects

  A run is `tainted?` once a call that reaches outside (`open_world?`) has answered it: the
  answer is content its host did not write. In-loop reads and writes inside the
  application never taint. Taint is recorded here; whether it asks is each effect's own
  declaration (`asks_when_tainted?`). An escalated approval has no expiry of its own: the
  declaration carries no `approval_expires_in`.

  A run started with `mode: :eval` (a suite case) or `:shadow` (a candidate beside live
  work) takes its steps and model calls like any run, and its in-loop reads run as its
  executing actor, but nothing it asks for has an effect. Each tool call is still an
  invocation, recorded with the run's mode, and the host's invocation resource answers
  it from the run's `fixtures` instead of running its target (`AshAgent.Invocation`,
  "Invocations of a run that is not live"). The host is told the mode when it names who
  the run executes as (`c:AshAgent.ExecutionIdentity.run_principal/3`).

  A run that is not live may pin a version other than the latest published one, a draft
  included, by `agent_version_id`: this is how a prompt is tried on the cases it will
  be judged by, before it is published. A live run never does.

  `needs_step` is a calculation, not a counter: a run that is not paused is `queued`, or
  `waiting` on `:tools` with none of its invocations still open. Every invocation that finishes can
  wake the run (`AshAgent.Run.Changes.Wake`, which the host attaches to its invocation
  resource), and the `:step` sweep picks up any run whose wake-up was lost.

  Fencing and the budget use a filter on the update and `optimistic_lock`, never an
  atomic update, so they work on hosts whose audit wrapper refuses atomics.

  ## What the fragment does not declare

  Tenancy, ownership, policies, triggers, relationships to host resources, encryption
  and the `postgres` block. `input`, `output`, `variables`, `blocked_reason` and `park_evidence`
  are marked `sensitive?`; a host that encrypts content at rest seals them, and may seal
  `verdict`, which holds the reasons of the checks and a person's note and so may quote the
  answer. The package reads and writes each of the six through `AshAgent.Sealed`. Any other
  attribute of the fragment must stay as it is.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshStateMachine, AshAgent.Run.Dsl]

  @failure_classes AshAgent.Invocation.failure_classes()

  @park_reasons [:needs_person]
  @person_held [:review | @park_reasons]
  @blocked_on [:tools, :human, :budget, :limit, :review | @park_reasons]

  @doc """
  What a host's `c:AshAgent.Runtime.prepare_messages/2` may park a run on
  (`{:park, blocked_on, reason}`): `:needs_person`.
  """
  @spec park_reasons() :: [atom()]
  def park_reasons, do: @park_reasons

  @doc """
  What a run may wait on that only a person takes it off: `:review` (`decide`) and the park
  reasons (`resume`). A host's own sweep of waiting runs past their deadline leaves these alone.
  A paused run is not among them: its deadline keeps running.

      iex> AshAgent.Run.person_held()
      [:review, :needs_person]
  """
  @spec person_held() :: [atom()]
  def person_held, do: @person_held

  @doc """
  Whether a run, or what it waits on, is held for a person (`person_held/0`): a row is when it
  is `waiting` on one of them.

      iex> AshAgent.Run.person_held?(:needs_person)
      true

      iex> AshAgent.Run.person_held?(%{status: :waiting, blocked_on: :review})
      true

      iex> AshAgent.Run.person_held?(%{status: :waiting, blocked_on: :limit})
      false

      iex> AshAgent.Run.person_held?(%{status: :queued, blocked_on: nil})
      false
  """
  @spec person_held?(map() | atom() | nil) :: boolean()
  def person_held?(%{status: :waiting, blocked_on: blocked_on}), do: person_held?(blocked_on)
  def person_held?(%{}), do: false
  def person_held?(blocked_on), do: blocked_on in @person_held

  state_machine do
    state_attribute :status
    initial_states [:queued]
    default_initial_state :queued

    transitions do
      transition :claim_step, from: [:queued, :waiting], to: [:running, :waiting, :failed]

      transition :record_step,
        from: :running,
        to: [:running, :queued, :waiting, :completed, :failed]

      transition :recover, from: :running, to: :queued
      transition :extend, from: :waiting, to: :queued
      transition :request_cancel, from: [:queued, :running, :waiting], to: :cancelled
      transition :decide, from: :waiting, to: [:completed, :queued, :failed]
      transition :extend_envelope, from: :waiting, to: :queued
      transition :resume, from: :waiting, to: :queued
    end
  end

  changes do
    # A run's `START`: any create of the run resource, since a create is the start of
    # a run. The terminal events are attached per update action that can end one
    # (`claim_step`, `record_step`, `request_cancel`, `decide`), never globally: this
    # change does not implement `atomic/3`, and a global one would refuse every host
    # update action on this resource that requires atomic execution, emitter or not.
    change AshAgent.OpenLineage.Change, on: [:create]
    change AshAgent.Sealed.NameErrors, on: [:create, :update, :destroy]
  end

  actions do
    defaults [:read]

    create :start do
      description "Start a run of an agent's latest published version."

      accept [
        :input,
        :run_key,
        :origin,
        :subject_type,
        :subject_id,
        :mode,
        :fixtures,
        :variables,
        :mission_id
      ]

      argument :agent, :string do
        description "The agent's key."
        allow_nil? false
        constraints max_length: 255
      end

      argument :agent_version_id, :uuid do
        description """
        A specific version of the agent to pin instead of its latest published one, which
        may be a draft. Only a run that is not live may name one.
        """
      end

      change AshAgent.Run.Changes.Start
    end

    create :continue do
      description """
      Carry on from a run that completed or failed, in a new run with the person's note as its
      next turn. The run continued is not changed.
      """

      accept [:run_key]

      argument :run_id, :uuid do
        description "The run to continue: one that completed or failed."
        allow_nil? false
      end

      argument :note, :string do
        description "What the person says: the new run's next user turn."
        allow_nil? false
        constraints min_length: 1, max_length: 8_000
        sensitive? true
      end

      change AshAgent.Run.Changes.Continue
    end

    update :claim_step do
      description "Take the lease for one step of a run that has work to do."
      accept []
      require_atomic? false

      argument :lease_for, :integer do
        description "How long the lease lasts, in milliseconds."
        allow_nil? false
        default 300_000
        constraints min: 0
      end

      change filter(expr(status in [:queued, :waiting]))
      change optimistic_lock(:lease_epoch)
      change AshAgent.Run.Changes.ClaimStep
      change AshAgent.Delegation.Changes.End
      change AshAgent.OpenLineage.Change
    end

    update :record_step do
      description """
      Append messages to the run's journal, request the tool calls that need governing, and
      move the run on. Refused unless `epoch` still holds the lease.
      """

      accept [:output]
      require_atomic? false

      argument :epoch, :integer, allow_nil?: false

      argument :steps, {:array, :map} do
        description "The messages to append, in order: `%{role, parts, tool_calls}`."
        allow_nil? false
        default []
        sensitive? true
      end

      argument :invocations, {:array, :map} do
        description """
        The tool calls to request: `%{tool_call_id, step_seq, target, args}`, each
        through the host's invocation resource, as the run's requester.
        """

        allow_nil? false
        default []
        sensitive? true
      end

      argument :outcome, :atom do
        allow_nil? false
        constraints one_of: [:running, :queued, :waiting, :completed, :failed]
      end

      argument :blocked_on, :atom, constraints: [one_of: @blocked_on]

      argument :blocked_reason, :string do
        description """
        With `blocked_on` a park reason: why the host parked the run. With `outcome`
        `:failed`: why it would have parked once more.
        """

        constraints max_length: 2_000
        sensitive? true
      end

      argument :park_kind, :atom do
        description "With `blocked_on` a park reason: the kind of help the run needs."
        constraints one_of: AshAgent.Run.Park.kinds()
      end

      argument :park_evidence, {:array, :string} do
        description "With `blocked_on` a park reason: references to what the park rests on."
        constraints max_length: 20, items: [max_length: 500]
        sensitive? true
      end

      argument :parks, :integer do
        description "Parks the step adds to `park_count`."
        allow_nil? false
        default 0
        constraints min: 0
      end

      argument :failure_class, :atom, constraints: [one_of: @failure_classes]
      argument :error_code, :string, constraints: [max_length: 256]
      argument :model_calls, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      argument :tool_calls, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      argument :repairs, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      argument :prompt_fingerprint, :string

      argument :self_checked, :boolean do
        description "Whether the step gave the run its self-check turn (`self_checked?`)."
        allow_nil? false
        default false
      end

      argument :verdict, :map do
        description "The done-condition's verdict on the step's answer, for a run under a mission."
      end

      argument :tainted, :boolean do
        description "Whether the step took in a result from outside (`tainted?`)."
        allow_nil? false
        default false
      end

      argument :lease_for, :integer do
        description """
        With outcome `:running`: renew the lease for this many milliseconds from now, under
        the same epoch (the done-condition's lease).
        """

        constraints min: 0
      end

      change filter(expr(status == :running and lease_epoch == ^arg(:epoch)))
      change AshAgent.Run.Changes.RecordStep
      change AshAgent.Delegation.Changes.End
      change AshAgent.OpenLineage.Change
    end

    update :recover do
      description "Queue again a running run whose lease expired."
      accept []
      require_atomic? false

      change filter(expr(status == :running and lease_expires_at <= now()))
      change transition_state(:queued)
      change set_attribute(:lease_expires_at, nil)
      change AshAgent.Run.Changes.EnqueueStep
    end

    update :reserve do
      description """
      Hold tokens of the run's budget for one model call, before the call is made
      (`AshAgent.Run.Budget`). Refused with `AshAgent.Run.BudgetExhausted` when fewer are left.
      """

      accept []
      require_atomic? false

      argument :run_id, :uuid do
        description "The run whose step makes the call."
        allow_nil? false
      end

      argument :epoch, :integer do
        description "The lease of that run the call is made under."
        allow_nil? false
      end

      argument :tokens, :integer, allow_nil?: false, constraints: [min: 1]

      change optimistic_lock(:budget_lock)
      change AshAgent.Run.Changes.Reserve
    end

    update :settle do
      description """
      Release a call's hold and record the tokens it used, after the call
      (`AshAgent.Run.Budget`).
      """

      accept []
      require_atomic? false

      argument :run_id, :uuid, allow_nil?: false
      argument :epoch, :integer, allow_nil?: false
      argument :prompt_tokens, :integer, allow_nil?: false, constraints: [min: 0]
      argument :output_tokens, :integer, allow_nil?: false, constraints: [min: 0]

      argument :cached_prompt_tokens, :integer do
        description "Those of `prompt_tokens` the provider read from its cache: recorded, not spent."
        allow_nil? false
        default 0
        constraints min: 0
      end

      change optimistic_lock(:budget_lock)
      change AshAgent.Run.Changes.Settle
    end

    update :extend do
      description """
      Raise the run's token budget by `tokens`. A run waiting on its budget is queued again.
      """

      accept []
      require_atomic? false

      argument :tokens, :integer, allow_nil?: false, constraints: [min: 1]

      change optimistic_lock(:budget_lock)
      change AshAgent.Run.Changes.Extend
    end

    update :pause do
      description """
      Pause a run that has not finished: it takes no further step until a person resumes it.
      A step it is taking now is finished, and tool calls it has asked for are not held.
      """

      accept []
      require_atomic? false

      change filter(expr(status in [:queued, :running, :waiting] and is_nil(paused_at)))
      change {AshAgent.Run.Changes.Hold, act: :pause}
    end

    update :resume do
      description """
      Let a paused run go on from where it stands, or a parked one (`blocked_on` one of
      `park_reasons/0`) take its next step. With `note`, the person's words are the run's next
      user turn.
      """

      accept []
      require_atomic? false

      argument :note, :string do
        description "What the person says to the run: its next user turn."
        constraints max_length: 8_000
        sensitive? true
      end

      change filter(
               expr(
                 status in [:queued, :running, :waiting] and
                   (not is_nil(paused_at) or (status == :waiting and blocked_on in ^@park_reasons))
               )
             )

      change {AshAgent.Run.Changes.Hold, act: :resume}
      change AshAgent.Run.Changes.Resume
      change AshAgent.Run.Changes.EnqueueStep
      change AshAgent.Delegation.Changes.WakeChildren
    end

    update :request_cancel do
      description "Cancel a run that has not finished, and its tool calls that have not started."
      accept []
      require_atomic? false

      change filter(expr(status in [:queued, :running, :waiting]))
      change transition_state(:cancelled)
      change set_attribute(:cancel_requested_at, &DateTime.utc_now/0)
      change set_attribute(:blocked_on, nil)
      change {AshAgent.Run.Changes.Clear, fields: [:blocked_reason, :park_evidence]}
      change set_attribute(:park_kind, nil)
      change set_attribute(:parked_at, nil)
      # Its lease stays: the worker that holds it may be in a model call, which nobody has
      # counted yet (`AshAgent.Mission.Account`). `settle` ends it.
      change AshAgent.Run.Changes.CancelInvocations
      change AshAgent.Delegation.Changes.End
      change AshAgent.OpenLineage.Change
    end

    update :decide do
      description """
      A person decides a run that waits on review (`blocked_on: :review`): `:accept` completes
      it with the answer it holds; `:repair` queues it with `note` as a repair turn; `:reject`
      fails it as `:rejected`. Who may decide is the host's policy.
      """

      accept []
      require_atomic? false

      argument :decision, :atom do
        allow_nil? false
        constraints one_of: [:accept, :repair, :reject]
      end

      argument :note, :string do
        description "What the person says: the repair turn's text, or why they decided."
        constraints max_length: 8_000
        sensitive? true
      end

      change filter(expr(status == :waiting and blocked_on == :review))
      change AshAgent.Run.Changes.Decide
      change AshAgent.Delegation.Changes.End
      change AshAgent.OpenLineage.Change
    end

    update :accept do
      description """
      A person accepts what a completed run did, bound to the digest of what they read. Recorded
      once; it changes nothing else of the run. Who may accept is the host's policy.
      """

      accept []
      require_atomic? false

      argument :digest, :string do
        description "The digest of what the person read and accepts, as the host computes it."
        allow_nil? false
        constraints max_length: 128
      end

      change filter(expr(status == :completed and is_nil(accepted_at)))
      change AshAgent.Run.Changes.Accept
    end

    update :extend_envelope do
      description """
      Raise a mission run's envelope meters by the amounts given. A run waiting on a meter of
      its envelope is queued again. Who may extend it is the host's policy.
      """

      accept []
      require_atomic? false

      argument :prompt_tokens, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      argument :output_tokens, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      argument :tool_calls, :integer, allow_nil?: false, default: 0, constraints: [min: 0]

      change filter(expr(status == :waiting and blocked_on == :limit and not is_nil(mission_id)))
      change AshAgent.Run.Changes.ExtendEnvelope
    end

    action :step, :atom do
      description "Claim a run that has work to do, make one model call, and record it."

      constraints one_of: AshAgent.Run.Stepper.outcomes()
      transaction? false

      argument :primary_key, :map, allow_nil?: false

      run AshAgent.Run.Actions.Step
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :run_key, :string do
      allow_nil? false
      public? true
      constraints max_length: 512
      description "The run's stable key, unique per tenant."
    end

    attribute :origin, :atom do
      allow_nil? false
      public? true
      default :direct
      constraints one_of: [:direct, :assistant, :bpmn, :acp, :eval, :schedule]
      description "What started the run."
    end

    attribute :mode, :atom do
      allow_nil? false
      public? true
      default :live
      constraints one_of: [:live, :shadow, :eval]

      description """
      Whether the run's tool calls really run (`:live`), or are answered from `fixtures`
      (`:shadow`, `:eval`).
      """
    end

    attribute :fixtures, :map do
      allow_nil? false
      public? true
      default %{}

      description """
      What a run that is not live answers its tool calls with, by target:
      `%{"Resource.Module.action" => result}`.
      """
    end

    attribute :variables, :map do
      allow_nil? false
      public? true
      default %{}
      sensitive? true

      description """
      The values of the `{{name}}` variables in the pinned version's instructions. A run
      that leaves one without a value does not start.
      """
    end

    attribute :subject_type, :string do
      public? true
      constraints max_length: 255

      description "The resource of the record the run is about, as its module name, when it is about one."
    end

    attribute :subject_id, :string do
      public? true
      constraints max_length: 255
      description "The primary key of the record the run is about."
    end

    attribute :agent_key, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :agent_version_id, :uuid do
      allow_nil? false
      public? true
      description "The agent version the run is pinned to."
    end

    attribute :input, :string do
      public? true
      sensitive? true
      description "What the run was asked: the conversation's first message."
    end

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

      description "Who the run's steps and tool calls run as (`AshAgent.ExecutionIdentity`)."
    end

    attribute :tainted?, :boolean do
      allow_nil? false
      public? true
      default false

      description """
      Whether the run has taken in a result from outside: the answer to a call of a target
      that reaches outside the application (`open_world?`). Set once, never cleared. It is
      recorded, not enforced: a host reports it, or admits on it.
      """
    end

    attribute :blocked_on, :atom do
      public? true
      constraints one_of: @blocked_on
      description "What a waiting run waits for."
    end

    attribute :blocked_reason, :string do
      public? true
      sensitive? true
      constraints max_length: 2_000

      description """
      Why its host parked a run that waits on a park reason (`park_reasons/0`), or would
      have parked one that failed as `"park_limit"`.
      """
    end

    attribute :park_kind, :atom do
      public? true
      constraints one_of: AshAgent.Run.Park.kinds()

      description """
      What kind of help a parked run needs (`AshAgent.Run.Park`); nil when its host parked it
      with a string.
      """
    end

    attribute :park_evidence, {:array, :string} do
      public? true
      sensitive? true
      constraints max_length: 20, items: [max_length: 500]
      description "References to what a park rests on (`AshAgent.Run.Park`)."
    end

    attribute :parked_at, :utc_datetime_usec do
      public? true
      description "When its host parked a run that waits on a park reason."
    end

    attribute :park_count, :integer do
      allow_nil? false
      public? true
      default 0
      description "Times the run has been parked for a person (`max_parks` caps them)."
    end

    attribute :step_seq, :integer do
      allow_nil? false
      public? true
      default 0
      description "The `seq` of the last message in the run's journal."
    end

    attribute :step_count, :integer do
      allow_nil? false
      public? true
      default 0
      description "Model calls the run has made."
    end

    attribute :claims_since_turn, :integer do
      allow_nil? false
      public? true
      default 0

      description """
      Claims taken since the run last recorded a turn of the model: the attempts that came to
      nothing, and the one under way (`AshAgent.Run.Reading`).
      """
    end

    attribute :tool_call_count, :integer do
      allow_nil? false
      public? true
      default 0
    end

    attribute :repair_count, :integer do
      allow_nil? false
      public? true
      default 0
      description "Turns the run has been given to repair an answer that did not cast."
    end

    attribute :budget_limit, :integer do
      public? true
      description "Tokens the run may spend: the version's `token_budget` when it started."
    end

    attribute :budget_spent, :integer do
      allow_nil? false
      public? true
      default 0

      description """
      Tokens the run's settled model calls used, less the prompt tokens their provider read
      from its cache.
      """
    end

    attribute :budget_reserved, :integer do
      allow_nil? false
      public? true
      default 0
      description "Tokens held for model calls that have not settled: the sum of `budget_holds`."
    end

    attribute :budget_holds, :map do
      allow_nil? false
      public? true
      default %{}

      description """
      Each hold not yet settled, by the lease that took it: `%{"<run id>:<lease epoch>" => tokens}`.
      """
    end

    attribute :budget_lock, :integer do
      allow_nil? false
      public? true
      default 0

      description "Incremented by every budget write; `reserve`, `settle` and `extend` lock on it."
    end

    attribute :deadline_at, :utc_datetime_usec, public?: true

    attribute :lease_epoch, :integer do
      allow_nil? false
      public? true
      default 0
      description "Incremented by every claim. A record must name the epoch it claimed with."
    end

    attribute :lease_expires_at, :utc_datetime_usec, public?: true
    attribute :cancel_requested_at, :utc_datetime_usec, public?: true

    attribute :paused_at, :utc_datetime_usec do
      public? true
      writable? false

      description """
      When a person paused the run. While it is set, a run that has not finished claims no step.
      """
    end

    attribute :output, :map do
      public? true
      sensitive? true
      description "The answer, cast to the version's `output_type`: `%{\"value\" => value}`."
    end

    attribute :failure_class, :atom do
      public? true
      constraints one_of: @failure_classes
    end

    attribute :error_code, :string do
      public? true
      constraints max_length: 256
    end

    attribute :prompt_fingerprint, :string do
      public? true

      description "The fingerprint of the instructions and tools the last model call was made with."
    end

    attribute :mission_id, :uuid do
      public? true
      description "The mission the run works under (`AshAgent.Mission`), when it has one."
    end

    attribute :criteria_lock, :string do
      public? true
      constraints max_length: 256
      description "The criteria lock of the mission when the run started under it."
    end

    attribute :approval_digest, :string do
      public? true
      constraints max_length: 64

      description """
      The digest of the mission's approval the run started under
      (`AshAgent.Mission.Approval`): the run goes on only while the mission has that one.
      """
    end

    attribute :envelope, :map do
      allow_nil? false
      public? true
      default %{}

      description """
      The meters of the mission's envelope the run may spend, beside its version's limits:
      `%{"prompt_tokens" => n, "output_tokens" => n, "tool_calls" => n}`, each present only
      when the mission sets it. A run that reaches one waits on `:limit`.
      """
    end

    attribute :prompt_tokens_used, :integer do
      allow_nil? false
      public? true
      default 0

      description """
      Prompt tokens the run's model calls used, as their provider reports them, cached reads
      included. What a budget counts is this less `cached_prompt_tokens_used`.
      """
    end

    attribute :cached_prompt_tokens_used, :integer do
      allow_nil? false
      public? true
      default 0

      description """
      Those of `prompt_tokens_used` the provider read from its cache. Neither the token budget
      nor the envelope's `prompt_tokens` counts them.
      """
    end

    attribute :output_tokens_used, :integer do
      allow_nil? false
      public? true
      default 0
      description "Output tokens the run's model calls used."
    end

    attribute :self_checked?, :boolean do
      allow_nil? false
      public? true
      default false

      description "Whether the run has had its self-check turn (`AshAgent.Mission.DoneCondition`)."
    end

    attribute :verdict, :map do
      public? true

      description """
      The last verdict of the run's done-condition, for a run under a mission
      (`AshAgent.Mission.Verdict`), and any decision a person made on it.
      """
    end

    attribute :accepted_digest, :string do
      public? true
      writable? false
      constraints max_length: 128

      description "The digest of what the person who accepted the completed run had read (`accept`)."
    end

    attribute :accepted_by, :map do
      public? true
      writable? false

      description """
      Who accepted the completed run: their principal (`AshAgent.ExecutionIdentity`), with
      string keys.
      """
    end

    attribute :accepted_at, :utc_datetime_usec do
      public? true
      writable? false
      description "When a person accepted the completed run. A run without one is not accepted."
    end

    attribute :correlation_id, :string, public?: true
    attribute :traceparent, :string, public?: true

    attribute :continued_from_id, :uuid do
      public? true
      writable? false

      description """
      The run this one continues (`continue`): one that completed or failed, which a person
      carried on from with a note. A run is continued once (identity `continued_once`).
      """
    end
  end

  identities do
    identity :unique_key, [:run_key]

    # A run is continued once (`AshAgent.Run.Changes.Continue`): of two continuations of the
    # same run that race, the second is refused. Runs that continue none are all nil.
    identity :continued_once, [:continued_from_id] do
      message "the run has been continued already: continue its latest continuation"
    end
  end
end

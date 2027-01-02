<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent fragments

## `AshAgent.Invocation`

One row for each request to run an action that has effects: a stable key, a keyed digest of the arguments, a lease
that fences stale workers, and a typed outcome. Include it on a resource built from your own base:

```elixir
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
        # see triggers.md
      end
    end
  end
end
```

Expose `invoke` through a code interface on your domain; it is the entry point:

```elixir
resource MyClinic.Execution.Invocation do
  define :invoke, action: :invoke, args: [:target, :args]
end

MyClinic.Execution.invoke(
  "MyClinic.Credentials.Credential.activate",
  %{"id" => credential_id},
  %{key: "review:#{review_id}"},
  actor: nurse
)
```

### Rules

1. A target is `"<resource module>.<action>"`, and only an action with an `effects` declaration can be invoked.
   Declare every action you mean to govern.
2. `args` is the action's inputs as JSON would carry them; for an update or a destroy it also carries the subject's
   primary key. The request checks them against the action without running it or its changes, and records a row that
   does not fit as `rejected`. A live request is then prechecked as its executing principal
   (`c:AshAgent.ExecutionIdentity.precheck_actor/1`, when you implement it): the action's own changes and validations
   — a state machine's transition check included — and the principal's authority over exactly that change, with no
   hooks run. What either refuses is rejected at request time (`invalid_request`, `not_permitted`), with the per-field
   errors as `rejection_details`, before anyone is asked to approve it; execution checks everything again. The subject
   is read as the caller, with the caller's authorization: a record they cannot read is rejected with the same message
   as one that does not exist, so `invoke` reveals nothing outside what they may read, and a refusal of permission
   never says why or whether a record exists. Give the people who ask read access to the records they ask to act on.
3. Use one key per request. The same key with the same target, arguments, principal and parent returns the existing
   row; the same key with anything different is `AshAgent.Invocation.IdempotencyConflict`. Nothing is upserted.
   A request's `reason` (free text for whoever approves it) is not part of that comparison: the same key with other
   wording returns the existing row, which keeps the reason it was first given. No digest covers `reason` and an
   approval does not bind it.
4. Do not call `invoke` inside a transaction you opened: a concurrent request with the same key is detected by the
   key's unique identity, and the failed insert would abort your transaction.
5. `request` derives everything else on the row (principal, kind, mode, lineage, the effects snapshot, digests,
   preconditions, status). Do not add actions that accept those columns.
6. A row in `succeeded`, `failed`, `rejected`, `stale` or `cancelled` keeps its outcome. Two named exceptions: `retry`
   makes a row that failed with `:transient` ready again, and `complete_external` appends a late callback to a final
   row's `evidence`. Do not add update actions that bypass the state machine.
7. Every claim compares the row's `target_digest` with the target as declared now. A row whose target changed since it
   was requested (its inputs or its effects declaration) becomes `stale` with `error_code: "target_changed"` and does
   not run, so a deploy that changes a target leaves its queued and approved rows stale. Request them again. A row an
   earlier attempt of which may have reached outside (an outside target made ready again after a lost lease or a
   failed attempt) is never ended as though nothing ran: where it would go `stale`, be cancelled from `ready`, or fail
   before its target runs, it becomes `outcome_unknown` with the same `error_code`, and reconciliation settles it.
8. A row that waits for an approval records what the approval binds: `authorization_details` (RFC 9396's shape: a
   URN `type` naming the action, `actions`, the subject as `identifier`, and the target digest, arguments digest and
   preconditions), its `approval_digest` (SHA-256 of the RFC 8785 canonical JSON) and `approval_expires_at` from the
   declaration's `approval_expires_in`. `apply_decision` makes an approved row ready only while the digest recomputed
  from the row, the target as declared now and the preconditions' records as they stand now still matches, and
  the approval has not expired; otherwise the row is `stale` with `error_code` `"subject_changed"`, `"target_changed"`,
  `"manifest_changed"`, `"approval_expired"`, `"approval_changed"`, `"approval_basis_retired"` (an old approval
  whose rule is gone) or `"approved_by_requester"` (a self-approval
  the posture in force no longer allows; see `documentation/topics/approval-postures.md`). An approved row also
  records what its approval rested on as `approval_basis` (`AshAgent.Approval.Basis`). Old rows may load
  `:sole_administrator` or `:unknown` there: show them by `Basis.label/1`, never write them, and decide nothing on
  them (`Basis.past?/1`). A host that keeps releases implements
   `AshAgent.ReleaseManifest` and names it as `release_manifest` in the `invocation` section: `request` then records
   the active release as `release_manifest_id` and the approval binds its digest as `manifest_digest`, so an approval
   does not survive a change of release. The same module may implement `agent_version/2`, the version of an agent the
   active release pins: a live run then starts on it, and publishing a candidate does not make it live. Every claim checks the same again, and the executor checks the
   subject once more on the record the target is about to write: a subject written after the claim makes the row
   `stale` (`mark_stale`) and nothing runs. Bump `version_number` on every write of a subject with an optimistic lock
   (`optimistic_lock(:version_number)`), or a changed subject goes unseen, and a write that races the target's own is
   not fenced to the approved version.
9. If your audit wrapper refuses atomic updates, nothing changes: fencing is a filter on the update plus
   `optimistic_lock`, never an atomic update.
10. Set `lifecycle?: false` (or the equivalent) if your base resource installs a state machine of its own: the
   fragment's state machine is the row's lifecycle, and two do not merge.

11. Put `validate {AshAgent.Validations.Governed, invocation: MyClinic.Invocation}` on an action whose only door is
    `invoke`. It refuses the action unless the invocation named in `context.ash_agent` is `executing` under the lease
    epoch named there, for this action, with an `args_digest` matching the inputs the action was given (and, for an
    update or a destroy, the primary key of the record it acts on), and run as the principal it executes as
    (`principal_of/1`), by the executor that claimed it: the context must carry `lease_token`, the secret the
    executor was given at its claim, whose digest the claim stored. The requester knows everything else (the row's
    id and key, the epoch, its own arguments), so without it they could run the action themselves beside the
    executor. A context alone is not enough: the validation reads the row. It has an `atomic/3`, so an
    update stays atomic, and it is temporal safe. Anything else is `AshAgent.Invocation.Ungoverned` (invalid), whose
    `reason` names the check that failed. Every other caller of the action (seeds, fixtures, other doors) must then
    go through `invoke`, so put it only on actions whose callers you have moved.

### Execution paths

Which path a claimed row takes depends on the target's effects declaration:

| Target | Path | An expired lease |
|---|---|---|
| `open_world?: false` | The target and the completion in one transaction: exactly one committed effect | Re-readied (`requeue`): the effect rolled back |
| `open_world?: true, idempotent?: true` | The call goes out with no transaction open; the completion follows under the fence | Re-readied, while attempts are left: the call is repeated with the same key. Then `outcome_unknown` |
| `open_world?: true`, not idempotent | As above | `outcome_unknown`, then reconciled. Never called again blindly |
| Returns an `AshAgent.Invocation.Dispatch` | `dispatched`: no lease, until `deadline_at` | — |

    While an outside call is out, its worker renews the lease (`renew_lease`, every third of it), so a call slower
    than the lease is left to finish and only a worker that is gone is reconciled. A call that never returns keeps
    its row `executing`: give every outside target a timeout of its own.
    A target that reaches a provider only when it is told the call is live (an `ash_operations` operation reads
    `context.execution_context`, and refuses a call without it) is refused through an invocation until the resource's
    `invocation` section sets `pass_execution_context? true`. The target and its `reconcile_with` lookup are then told
    the row's own mode: `:live`, or `:eval` or `:shadow` for a run that is not live, whose outside calls never run
    anyway. No caller, argument or model can set it. Turning it on lets every live invocation of that resource reach
    such providers, so it is the host's decision and is off by default. An in-loop read stays inside and is told nothing.
12. An idempotent outside target sends `context.ash_agent.invocation_key` as the outside service's idempotency key.
    Declare `idempotent?: true` only when it does: the declaration is what lets an expired lease call it again.
13. Give an outside target that is not idempotent a `reconcile_with` lookup when the outside service can be asked by
    key. Without one, every lost acknowledgement waits for a person.
14. A `reconcile_with` action is a `:read` (a record found means the effect happened) or a generic action returning
    `:succeeded`, `:not_found` or `:unknown`, or a map with that as `outcome` and optionally `effect_ref` and
    `effect_system`. It gets the target's arguments it declares as inputs, and `invocation_key` if it declares one.
    It must not change anything.
15. Return `AshAgent.BusinessError` (with a stable `code`) for a refusal the domain makes, so a process can route on
    it. Never build the code from what a model or a tool wrote: the sentence goes in `reason`, which is stored in
    `rejection_details` and is what an agent run's model reads. Implement `AshAgent.FailureClass` for your own error types (see `host-behaviours.md`); an unclassified error
    is `:permanent`, except from an outside target that had started (it built valid and reached its subject): there
    an unclassified error, or a raise, is `:indeterminate`, because the call may already have gone out, and only a
    forbidden error stays `:denied`. Classify the errors your outside targets return before they call out, so they
    are not taken for doubt.
16. A transient failure makes the row ready again after a backoff, up to `max_attempts` claims (the `invocation`
    section, default 3), then fails it as `:transient`; `retry` makes it ready again on purpose. An error that leaves
    an outside effect in doubt (`:indeterminate`) is retried only when the target is internal or idempotent, and an
    idempotent outside one out of attempts is `outcome_unknown`, not failed; a target that is not idempotent is
    `outcome_unknown` at once. An expired lease is taken over, or re-readied, only while attempts are left, so a
    worker that dies every time is not run forever.
17. An `outcome_unknown` row is settled by its `reconcile_with` lookup, by a callback through `complete_external`, or by
    a person: `request_resolution` asks, and `apply_resolution` applies `:succeeded`, `:failed` or `:retry`. Attach a
    change to `request_resolution` that opens your task, and one to `apply_resolution` that sets its `outcome` from the
    decided task.
18. Work a person does (answering an agent's question, say) is handed-on work: a target that returns an
    `AshAgent.Invocation.Dispatch` leaves its row `dispatched`, with no lease and no job, until `deadline_at`. Open the
    person's task in a change on `dispatch`, so it commits with the row, and complete the row from the decided task
    with `complete_external`, passing the answer as `result`: a run's next step reads it as the tool call's result. A
    `result` is recorded only on a row that succeeds now.

### What you add on the resource

| You add | Why |
|---|---|
| Tenancy and an owner column | The fragment has neither; stamp the owner on `request` from the actor |
| Policies | `invoke` and `request` for the people who may ask; `retry` and `request_cancel` for the people who may; every other action for your job runner alone |
| Encryption of `args`, `result` and `rejection_details` | All three are marked `sensitive?`; seal them if you encrypt content at rest |
| A check of `parent` | The fragment records the parent; whether the requester may name it is yours to decide |
| Showing `reason` to the approver | It is the requester's own text (an agent's as often as a person's), bounded at `AshAgent.Invocation.reason_max_length/0` characters, blank read as none. Escape it wherever you render it, and never read it as a decision or an instruction |
| The `:execute` trigger | `request` and `apply_decision` enqueue it for every ready row |
| The `:reconcile` trigger | It settles rows whose lease expired, whose dispatch deadline passed or whose outcome is unknown |
| A resolution task | Attach changes to `request_resolution` (open it) and `apply_resolution` (set its `outcome`) |
| An `AshAgent.FailureClass` implementation | For each error type of yours a target can return |
| Approval opening and deciding | Attach a change to `request` (rows that land in `awaiting_approval`) and to `apply_decision` (set its `outcome` from the decided task). The binding to the request is the fragment's (rule 8); which person may decide is the approval posture's (`AshAgent.Approval.Posture`, read through your `AshAgent.Approval.Authority`), and the row records what the approval rested on as `approval_basis` |
| A request for more information | `apply_decision` with `outcome: :request_info` parks the row in `request_info` (a waiting status, never claimed); open the requester's task there, and call `provide_info` when they answer. It returns the row to `awaiting_approval` with a new approval window and the same binding, so only a later approval makes it ready. An amendment is a new request, not an answer |
| Any check at claim | Attach a change to `claim`, for example re-checking that the approver still holds the approver role; to refuse the attempt, call `AshAgent.Invocation.Changes.Claim.stale/2`, which leaves a row an earlier attempt may have reached outside for reconciliation instead |

A change you attach with `changes do change MyChange, where: [action_is(:claim)] end` runs after the fragment's own
changes for that action and before its hooks.


## `AshAgent.Approval.PostureFragment`

One row per tenant, holding the approval posture in force there (`AshAgent.Approval.Posture`) and its end
date, with the one action that changes them. Include it on your tenant resource, name your
`AshAgent.Approval.Authority` and `AshAgent.ExecutionIdentity` implementations in its `approval_posture`
section, and read the posture the same way the package does: through the authority, never off the row directly.
The validation asks your authority about the tenant the row itself names: the value of `tenant_attribute` in the
section — the resource's primary key, when that is a single attribute and you name nothing — never a tenant a
caller passes.

`set_approval_posture` answers who may change it: one administrator raises the posture; the sole administrator,
an operator, or a change approved under four eyes lowers it; an `:implementation` posture needs an end date in
the future and within 120 days, and every other posture clears the end date. The four-eyes path is a seam:
name your invocation resource as `invocation` in the `approval_posture` section, declare the action a four-eyes
target with `posture_floor?: true`, and reach it through `invoke`; the validation verifies the invocation as
`AshAgent.Validations.Governed` does. Do not attach `Governed` to the action, which would refuse the direct
changes (`documentation/topics/approval-postures.md`). The fragment declares no primary key: your resource has one.

## `AshAgent.AgentVersion`

One immutable, numbered definition of an agent, which a run pins: `key` and `version`, an optional `label`, `instructions` (plain text),
`model_profile`, `toolset` (each target with its digest when the version was written), `limits`, `output_type`, and
`content_hash` over them. Lifecycle `draft → published → retired`, one way. When the latest published version is the live one, add
`AshAgent.AgentVersion.Changes.RetireSuperseded` to `apply_publish` (a global `change ... where: action_is(:apply_publish)`)
to retire the earlier ones as you publish; not when a release step chooses the live version. Declare an agent in code with
`use AshAgent.Agent` (key, an optional label, instructions, model profile, tools as `{resource, action}`, limits,
output type) and sync it with `register_from_code`.

```elixir
defmodule MyClinic.Execution.AgentVersion do
  use Ash.Resource,
    domain: MyClinic.Execution,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshAgent.Effects],
    fragments: [AshAgent.AgentVersion]

  postgres do
    table "agent_versions"
    repo MyClinic.Repo
  end
end
```

### Rules

1. Sync code-declared agents with `register_from_code`. It returns the key's latest version when the content hash is
   unchanged and writes nothing; otherwise it writes the next version as a draft. Run it on every boot or deploy.
2. Show a person an agent's `label`, not its key, and fall back to the key when it is `nil`. The label is one
   language's words: translate it through the host's own catalog (Gettext, with the label as the message id, declared
   in the host where the extractor finds it). The label is content, like the instructions: changing it writes the next
   version, which is published as any other. A version with no label hashes as it did before labels existed, so
   upgrading writes no new versions.
3. Instructions are plain text. The fragment ships no template language. A version is identified by `content_hash`;
   what a model was shown at a step is identified by `AshAi.Transcript.fingerprint/2`, recorded on the step.
4. A toolset target is `"<resource module>.<action>"`, as for an invocation. Its digest is the target's own
   (`AshAgent.Invocation.Target.digest/1`), derived when the version is written; a digest a caller supplies is
   ignored. A target that does not resolve, or declares no effects, is stored with a `nil` digest, and the version
   cannot be published.
5. `apply_publish` refuses a draft with a toolset target that declares no effects, or whose declaration or input
   schema changed since the draft was written, or with a limit missing
   (`AshAgent.AgentVersion.Definition.publish_problems/1`). Revise the draft, then publish.
6. Who runs act as is chosen at publish: `authority` defaults to the requester; an automation principal is named
   explicitly (`%{"type" => "automation", "name" => principal}`). `requesterless: true` is allowed only with an
   automation authority. Check that the principal exists on your resource; the fragment cannot.
7. Publish through an approval. Put `validate {AshAgent.Validations.Governed, invocation: MyClinic.Invocation}` and an
   effects declaration that asks for approval (`approval: :four_eyes, approver_role: ...`) on `apply_publish`, and
   reach it only through `invoke`. The approval binds the draft's `version_number`, so a draft revised while waiting
   goes stale. Check anything else you require of a published version (such as which model profiles may be used) in a
   validation of your own on `apply_publish`.
8. A run pins a version's id and calls `AshAgent.AgentVersion.Definition.check_pinned/1` before every step. A
   drifted toolset target is `AshAgent.AgentVersion.DefinitionDrift` (`reason: :definition_drift`): fail the run
   closed. Publishing a later version or retiring this one does not stop a run already pinned to it.
9. Start new runs on `latest_published` for the key. Never edit a published version; publish another.

### What you add on the resource

| You add | Why |
|---|---|
| Tenancy and ownership | Versions are numbered per key within whatever scope your base gives |
| Policies | Who may sync, draft, request a publish and retire |
| The governed publish path | An effects declaration and `Governed` on `apply_publish`, and an action that asks for it through `invoke` (rule 7) |
| Publish checks of your own | Allowed model profiles, known automation principals |
| Copying a shared baseline | `AshAgent.AgentVersion.Actions.RegisterFromCode.register/3` writes content from anywhere under the same rule as the sync, with `baseline_id` |

## `AshAgent.Run` and `AshAgent.Step`

A durable agent run: one row per run of a pinned agent version (`AshAgent.Run`), and its journal, one row per message
(`AshAgent.Step`). A run is rows and a trigger, not a process. Each `:step` job claims the run, makes one model call
through ash_ai's tool loop with no transaction open, and records what came back under the lease it claimed; a worker
that dies loses only the call it was making.

```elixir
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

  # oban triggers :step and :recover: see triggers.md
end

defmodule MyClinic.Execution.Step do
  use Ash.Resource,
    domain: MyClinic.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Step]

  postgres do
    table "agent_steps"
    repo MyClinic.Repo
  end
end
```

And on the invocation resource, so a finished tool call wakes its run, and a run that is not live has its tool calls
answered from fixtures (rule 12):

```elixir
invocation do
  # execution_identity, digest_key ...
  run MyClinic.Execution.Run
end

changes do
  change {AshAgent.Run.Changes.Wake, run: MyClinic.Execution.Run}, on: [:update]
end
```

### Rules

1. Start a run with `start` (the agent's key and the request as `input`). It pins the key's latest published version
   and refuses a drifted one. Who may start which agent, and who the run executes as, are your
   `c:AshAgent.ExecutionIdentity.run_principal/3`'s answer; a refusal is `AshAgent.Invocation.NoPrincipal`. A run
   about a record names it (`subject_type`, `subject_id`): the starter must be able to read it, and your own changes
   on `start` find it in the changeset context as `ash_agent.subject`, where an invocation's `request` leaves its
   subject. Seal the run's content under the subject's key there, so erasing the subject reaches the run.
2. Never run a tool's effect in the tool loop. Only an Ash `:read` action whose effects declaration has
   `open_world?: false` runs in the loop (as the executing actor, and only when `Ash.can?` says the actor may). Every
   other call stops the loop and becomes an invocation keyed `run:<run id>:<step seq>:<tool call id>`, with the run as
   its parent, requested as `c:AshAgent.ExecutionIdentity.requester_for/1`'s actor. A step repeated after a worker
   died reads the invocation's recorded result; nothing runs twice. An in-loop read, in the loop or run again on
   resume, has the run in its action context (`ash_agent: %{run_id: id}`); a read that must answer only inside a run
   can check for it there.
   A target your domain (or its resource) exposes as an ash_ai `tool` is offered under that tool's name, description
   and `action_parameters`: declare one for a read whose filter and sort controls a model should not see. Any other
   target is offered as `<resource last module segment>_<action>`.
3. One `:step` job is one model call (`max_iterations: 1`). A loop that ran reads and hit the limit is queued for the
   next step; that is not an error.
4. `claim_step` has one winner per epoch, and checks the deadline (`failed`, `:timeout`), drift (`failed`,
   `"definition_drift"`), `max_steps` and `max_tool_calls` (`waiting` on `:limit`) and the token budget (`waiting` on
   `:budget`). Nothing in the package lifts a limit: a run waiting on one waits for you. A run waiting on its budget
   waits until `extend` raises it, which queues it again.
5. `record_step` is fenced on the claimed epoch and the journal's `step_seq`. A refused record changes nothing: no
   step, no invocation, no transition. Give the job runner alone authority over `claim_step`, `record_step`,
   `recover`, `step` and the step resource's `append`.
6. An answer is cast to the version's `output_type`; one that does not cast gets a repair turn (a user message saying
   what was wrong), up to `max_repairs`, then the run fails as `:rejected`, `"output_uncastable"`.
7. `request_cancel` cancels the run and its invocations that have not started, in one transaction; an invocation that
   is executing records the request. Nothing done is undone: reversing an effect is a separate request. A run that
   fails cancels its unstarted invocations the same way.
8. `needs_step` is derived (queued, or waiting on `:tools` with no open invocation). Wake runs with
   `AshAgent.Run.Changes.Wake` on your invocation resource's updates, and keep the `:step` sweep: a lost wake-up costs
   a sweep's delay, never a parked run. An invocation resource that names its run resource (`run`) and lacks `Wake`
   does not compile: without it every run idles until the sweep.
9. To encrypt content at rest, seal the step's `parts` and, of the run, any of `input`, `output`, `variables`,
   `blocked_reason`, `park_evidence` and `verdict`. All but `verdict` are marked `sensitive?`. Seal `verdict` too when you
   seal `output`: it holds the reasons of the checks, which may quote the answer, and the note of a person's decision.
   Seal no other attribute of the fragment: the run resource gives a compiler warning that names it. The same holds
   for an invocation (`args`, `result`, `rejection_details`) and for a mission, of which nothing can be sealed, since
   its approval is compared with the mission as it is read.
   The package writes a sealed field as the argument of the same name while the action's changes run, whether the
   action declares it or not. A change of yours that seals it reads that argument in `change/3` and removes it; what
   is left is sealed by `ash_cloak` with your vault. A field is emptied by setting its `encrypted_` column to nil, with
   no key needed. A write that nothing seals is refused. Where you seal a run's `blocked_reason`, the log and the
   `:park` and `:fail_fast` telemetry events leave the host's reason out (`reason` is nil).
   Where you seal any of these fields, an error of `step`, `execute` and `reconcile`, whoever calls them, and of any
   other action of the run or invocation resource when a trigger or a scheduled action runs it, is an `AshAgent.Sealed.Error`: in your own code around
   them, and in a handler of the `:stop` and `:exception` telemetry events, read its `type` instead of matching on the
   exception. Anybody else who calls an update gets its errors in full. A value
   your code throws through `step`, `execute` or `reconcile` keeps only an atom, its own or the one a tuple starts
   with (`:not_an_exception` for anything else), so do not throw past them. A rollback reaches the transaction around
   the call, and a value given to `Repo.rollback/1` arrives as `:not_an_exception` unless it is an atom or an
   exception. See [triggers.md](triggers.md) for your own
   actions.
   Your done-condition gets the run as stored: open a sealed field with `AshAgent.Run.Journal.value/3`.
10. A model call that fails, or a model profile your runtime cannot use now, records nothing: the run stays `running`
    until its lease expires and `recover` queues it again, so the deadline bounds the retries.
11. Every model call holds what is left of the run's token budget before it is made (`reserve`) and is settled after
    it (`settle`: the hold released, the tokens its usage reports recorded), whatever became of it or of its run. Only a
    call whose worker died goes uncounted: nobody learns what it used.
    Both write under `optimistic_lock(:budget_lock)`, so holds read from one row are written once and never add up
    past `budget_limit`; a step whose reservation is refused waits on its budget (`"token_budget"`) and makes no call.
    A hold whose worker died is released by the run's next lease. Usage is known only after a call, so one call can
    use more than it held: that is recorded as spent, and the run waits on its budget at its next claim. Give the job
    runner alone `reserve` and `settle`; `extend` is for whoever may lift a run's budget (an operator, say).
    Input a provider read from its cache, when the call's usage says the input count includes it, is not added to
    `budget_spent`: `prompt_tokens_used` keeps the provider's total and `cached_prompt_tokens_used` records the cached
    part. Hosts generate a migration for that column.
12. A run started with `mode: :eval` (a suite case) or `:shadow` (a candidate beside live work) causes no effects.
    Name your run resource on the invocation resource (`run` in its `invocation` section) so each tool call takes the
    run's mode, read from the run row, never from the caller. Such a call never awaits an approval and is never
    claimed unless its target is a read that stays inside (`read_only?`, not `open_world?`); any other target is
    answered by `simulate` from the run's `fixtures` (`%{"Resource.Module.action" => result}`): `succeeded` with
    `simulated: true`, or `failed` with `"no_fixture"` (a target that declares `needs` is checked for providers first:
    effects.md). `prohibited_effect`-style checks are then queries over the
    run's invocations. `run_principal/3` is told the mode (`:mode` in its context), so you can run such a run as an
    evaluation principal whose grants exist only where evaluations run. Give the job runner alone `simulate`.

13. A run records `tainted?` once a call that reaches outside (`open_world?`, or an effects snapshot that says
    nothing) has succeeded and answered it: the answer is content the host did not write. In-loop reads and writes
    that stay inside never taint it. It is set once and never cleared. On its own it refuses nothing: an effect declared
    `asks_when_tainted?` asks a person once it is set (effects.md), and a host may also report it (an evaluation's
    injection lane) or admit on it. Hosts generate a migration for the column.
14. `pause` holds a run that has not finished (`paused_at`) and `resume` lets it go on. Both are for a person acting as
    themselves. A paused run claims no step, whatever finds it (a job, the sweep, a wake-up, `recover`, `extend`). A
    step already claimed is finished and recorded, the run's tool calls are not held, and its deadline keeps running.
    Pausing twice, resuming a run that is neither paused nor parked, and either on a finished run are refused and
    change nothing. Who may is your policy. Hosts generate a migration for the column.
15. Your runtime's `prepare_messages/2` may park a run for a person (`{:park, :needs_person, reason}`): before any model
    call, the run goes `waiting` on `:needs_person` with `blocked_reason`, `parked_at` and `park_count`, its lease released.
    Nothing claims it until a person calls `resume`, which queues it again and moves its `deadline_at` on by the time
    it spent parked. `resume` takes an optional `note`, appended as the next user turn as `decide :repair` appends a
    reviewer's; a note is refused on a `running` run, on one waiting on its tool calls, and on one waiting on `:review`
    (send a reviewer's note through `decide :repair`). A resume read before a later park is refused as stale. The `run`
    section's `max_parks` (default 3) caps parks: past it the run fails as `:permanent`, `"park_limit"`, and keeps
    that park's reason in `blocked_reason` (`blocked_on` is nil), so read `blocked_on`, not `blocked_reason`, to tell
    a parked run. A sweep of your
    own that fails waiting runs past their deadline must leave alone `AshAgent.Run.person_held/0` (`:review`,
    `:needs_person`); one that ends a parked run clears `blocked_reason`, `park_kind`, `park_evidence` and
    `parked_at` with `blocked_on`, as `request_cancel` does. `reason` may be an `AshAgent.Run.Park` instead of a string
    (host-behaviours.md): the run then says what kind of help it needs in `park_kind` and on what in `park_evidence`.
    Show them as untrusted text; they grant nothing. Hosts generate a migration for the columns.
    To tell someone, attach to the `[:ash_agent, :run, :park]` telemetry event (metadata `run_id`, `blocked_on`, `kind`,
    `reason`, `parks` counted before this one, `max_parks`). It is emitted after the run is written, also when the park
    failed the run instead (`"park_limit"`, `"park_in_child"`), so read the run's status.

### What you add on the resources

| You add | Why |
|---|---|
| Tenancy and ownership | A run is the requester's; copy its owner onto each step so the same grants read both |
| Policies | Who may start (a person, for themselves), read, cancel, `pause`, `resume` and `extend`; the machinery actions (`reserve` and `settle` among them) for the job runner only |
| The `:step` and `:recover` triggers | triggers.md |
| `Wake` on the invocation resource | A finished tool call enqueues its run's step |
| A check that a tool call's parent run is the requester's | `invoke` records whatever `parent` it is given |
| Sealing | `input`, `output` and `parts`, under the run's subject's key when it names one |
| `AshAgent.Runtime` | The model, and the guarded transport that records each call |

## `AshAgent.Run.Reading`

How a run is doing, for a person who looks after it: `:moving`, `:thinking`, `:waiting_on_person`, `:stalled`,
`:paused`, `:not_known`, or how it ended, with the reasons, its last progress and how long it has been silent.

```elixir
AshAgent.Run.Reading.read(facts, DateTime.utc_now(), recent: 120, pickup: 180, recovery: 180, attempts: 3)
```

It is a pure function: you read the rows as the person asking, and hand it their facts (the moduledoc lists them).
`AshAgent.Run.Readings.read(ids, run: Run, step: Step, invocation: Invocation, actor: actor, tenant: tenant)` gathers
them for you, as that actor, in a fixed number of queries, and returns the readings by run id. It is the only gatherer to
write: name your resources and the limits, and say how a call's wait on a task is read (`tasks:`) or what your base calls
its timestamps (`fields:`) when they differ from the defaults. A run resource without `AshAgent.Delegation` is read alone.

1. Say what you could not read. A fact that is missing, not loaded or forbidden makes the reading `:not_known`; never
   put `nil`, `[]` or a default in its place. `nil` means there is none.
2. Progress is a turn of the model or a call that succeeded by itself. Leave out of `last_call` a call a person settled
   or answered: what a person did is not the run's progress, and neither is a claim, a recovery or a resume.
3. Choose the limits from your own sweeps: `pickup` and `recovery` are longer than the interval of the `:step`,
   `:execute` and `:recover` sweeps with the time a queue takes, or every run reads stalled between two of them.
4. Do not call a run stalled because it has been silent. Show `silent_for` beside the reading.
5. Show an approved call by its `state` in `open_calls`. `:approved_not_run` is not a finished step; only `:done` is.
6. Read the whole tree in a fixed number of queries (`root_run_id`), never one per run.

## `AshAgent.Evidence` and `AshAgent.Span`

Two more append-only fragments, each on a resource of its own with its own table and `postgres` block.

1. `Evidence` is what a run's done-condition read, one row each time it gathered it: `checks` (maps your code stamped),
   `tree` (the code tree they ran on, nil when no tree names it) and `recorded_at`. Write it where you gather the checks,
   so a reader can point at a row, and it survives a restart. `latest_for_run` gives the one the run was decided on.
2. `Span` is a finished span in OpenTelemetry's shape (`trace_id`, `span_id`, `name`, `start_us`, `end_us`, `attributes`).
   `record` writes it; `for_trace` reads a trace in order. Put it in a domain no capture attaches to, so a capture never
   records its own writes. The fragment is the store only; what fills it is yours.
3. Neither declares tenancy, ownership, policies or relationships.

## `AshAgent.Delegation`

Opt-in, beside `AshAgent.Run` on the same resource. A run whose agent holds the target `MyClinic.Execution.Run.delegate`
may start a child run of another agent, with some of its own tools and a share of its budget, and reads its report as
the call's result.

```elixir
defmodule MyClinic.Execution.Run do
  use MyClinic.Resource,
    domain: MyClinic.Execution,
    extensions: [AshOban, AshAgent.Effects],
    fragments: [AshAgent.Run, AshAgent.Delegation]

  effects do
    action :delegate, kind: :execute, destructive?: false, open_world?: false, intent: :execute
  end
end
```

### Rules

1. A child can do less than its parent, never more: its tools must be in both agents' toolsets, it runs as the same
   principal (or an automation for the same person), about the same subject, inside the mission's
   `write_scope["actions"]`, and runs an agent the root run's mission admits (`admitted_agents`, at its pinned version
   when it pins one). Asking for more is refused as `delegation_refused`, with the reason in the call's
   `rejection_details`.
2. One level. A child delegates again only when its published version holds nothing but `delegate` and in-loop reads,
   and then only to a child that reads.
3. A grant is at most 40% of what is free of each meter, and the parent keeps at least 40% of what is unspent. An
   amount left out is the most that can be given, so an agent's instructions should say to leave them out. A run
   with no limit on a meter cannot delegate. `extend` refuses a child.
4. `budget_spent` of a run includes its children; `prompt_tokens_used`, `output_tokens_used` and `tool_call_count` are
   its own. Neither `budget_spent` nor the `prompt_tokens` meter counts what a provider read from its cache
   (`cached_prompt_tokens_used`, part of `prompt_tokens_used`). Do not sum `budget_spent` over a tree.
5. The answer of a child is a report (`AshAgent.Delegation.Report`), whatever its version's `output_type`. Only the
   envelope status `succeeded` is a success.
6. An approval of the `delegate` call approves starting the child and nothing it does.
7. A `delegate` call is for the version of the agent that was published when it was asked for, kept in the invocation's
   `preconditions` (`AshAgent.Delegation.Binding`): show an approver its `agent` and `version`. When that version is no
   longer the published one as the child would start, the call fails with a reason, and no child starts.
8. A run that ends cancels its children. A paused run holds them. A child's own pause is its own.
9. Name the arguments of a `delegate` call as content when you seal an invocation's `args`: `task` is the parent's
   text.

### What you add on the resource

| You add | Why |
|---|---|
| The effects of `delegate` | Required at compile time, `open_world?: false`. An `approval` there asks a person before a child starts |
| A migration | `parent_run_id`, `root_run_id`, `delegated_by_id` (unique), `delegation`, `delegated` |
| Policies | `delegate` for whoever an agent may run as, as any governed target; `hold_grant` and `settle_grant` for no one: the package writes them itself |
| Start grants | The parent's person needs one for each agent their agent may start |
| An ash_ai tool for `delegate` | Optional: a name and description of your own. Without one the default name is used |
| `AshAgent.Run.Changes.Wake` on the invocation resource | Already required: it also ends a child whose invocation was closed |

## `AshAgent.Mission`

A mission is the goal-bound unit of agent work: a goal held as acceptance criteria (with their lock), an envelope of
four meters (prompt tokens, output tokens, tool calls, a deadline), a write scope, an agent version, the agents its
runs may delegate to and a subject. A person approves it. Include it on your own base and name it in your run resource:

```elixir
defmodule MyClinic.Execution.Mission do
  use Ash.Resource,
    domain: MyClinic.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Mission]

  postgres do
    table "agent_missions"
    repo MyClinic.Repo
  end

  mission do
    execution_identity MyClinic.ExecutionIdentity
  end
end

# in the run resource
run do
  # ...
  mission MyClinic.Execution.Mission
  done_condition MyClinic.Execution.DoneCondition   # optional; AshAgent.Mission.DoneCondition.Default
end
```

### Rules

1. `define` writes a draft. A criterion is a map with string keys and an `"id"`; one with an `"observe"` list is
   checked deterministically, one without is judged. `criteria_lock` is the digest your acceptance tooling computes
   over the criteria's lock entries. A mission with no criteria is refused.
2. `approve` is a person's act: `c:AshAgent.ExecutionIdentity.principal_for/2` must name the actor a `:person`, and an
   approval asked for from inside an agent's work (an in-loop tool call, an executing invocation) is refused
   (`AshAgent.Mission.NotAPerson`). It binds the digest the person was shown (`AshAgent.Mission.Approval.digest/1`,
   over the goal, the criteria lock, the envelope, the write scope, the agent version and, when it sets them, the
   admitted agents and the done-condition): a mission revised since is
   refused. Show the person the done-condition the mission names, because it decides when the work is done. Write a policy for who may
   approve which mission.
3. `revise` changes the goal, the lock or the envelope; a change to what the approval bound returns the mission to
   draft. The write scope, the admitted agents, the done-condition and the agent version have no action that changes
   them: another one is a new mission. `retire` ends it. Either stops the mission's runs, its children included, at their next call
   (`AshAgent.Mission.Authority`): a call not yet claimed becomes `stale` and a run fails as `:denied`, both with
   `"mission_not_approved"`, after the results that were already out are recorded. A call that is executing finishes.
   A mission approved again on other terms is for another run: the runs of the earlier approval stay stopped. That
   goes for `:eval` and `:shadow` runs too; only the write scope does not hold them.
4. `start` with `mission_id` binds the run to an approved mission whose approval still holds, for the agent asked for.
   The mission is read as the starter. The run pins the mission's version (whatever the release pins), takes the
   mission's `criteria_lock`, the digest of its approval, its subject when the run names none, and the earlier deadline.
   Its `envelope` is what is free of the mission's: the prompt tokens, output tokens and tool calls a person approved
   are one account that all the mission's runs draw on (`AshAgent.Mission.Account`), not an amount for each. A run holds
   all that was free until it ends and gives back what it did not use, so a mission with a meter has one run at work at
   a time, and a start with nothing left is refused with the amounts. To run several at once, define several missions.
   The account is read off the runs: deleting a mission's finished run gives back what it spent.
5. A run under a mission is done when its done-condition says so (`AshAgent.Mission.DoneCondition`), not when its
   answer casts. On its first final answer it gets one self-check turn when your done-condition gives a prompt. Then:
   `met` completes it; `not_met` gives a repair turn naming the failed criteria, within `max_repairs`, then fails it
   as `:rejected`, `"criteria_not_met"`; anything else (`insufficient`, `review`, an unknown value, a check that
   raised) makes it wait on `:review` with its answer held. The verdict is recorded on the run (`verdict`) in the same
   write that moves it. Unknown never passes.
   A mission may name a done-condition of its own in `done_condition`, which decides its runs instead of the run
   resource's. A host lists the done-conditions a mission may name, `done_conditions [MyClinic.Missions.Audit]` in the
   `mission` section; any other name is refused at `define` and at `approve`, and with no list a mission names none.
   The name is kept as text. One that is no longer listed, or whose module no longer implements the behaviour, makes
   the verdict `insufficient`, so remove a module from the list only when no mission under way names it. The run's
   verdict records what decided in `done_condition` (`AshAgent.Mission.Verdict`). Hosts generate a migration for the
   column.
   A check runs in the step's own process. Work that may crash goes in `Task.Supervisor.async_nolink/2`, never in a
   linked `Task.async/1`: a linked process that dies ends the step with no verdict, and the model is asked again after
   the lease. After three answers in a row whose check did not finish, or outlived its lease, the run waits on
   `:review` with the last one. A worker stopped during a check, by a deploy say, counts as one of the three. A run that
   reaches `max_steps` first waits on `:limit` with no `output` and no verdict: read its answer in its last step, and
   give an agent that runs under a mission a `max_steps` over 3. `lease_for/2` gives milliseconds from 0 to a day; anything else leaves the run to a person.
6. A run waiting on `:review` is decided by a person with `decide`: `:accept` completes it with the answer it holds,
   `:repair` queues it with the note as a repair turn, `:reject` fails it as `:rejected`, `"verdict_rejected"`. Write
   a policy for who may decide.
   A run that has already completed or failed is final: a person who finds a flaw its checks missed continues it with
   `continue` (the run's id and a note, both required), which starts a new run and returns it. The new run names the
   ended one in `continued_from_id`, pins its version, works under its mission (which must still be approved for that
   version) about its subject, with its mode and variables, and starts from its conversation with the note as the next
   user turn (a call it never read is answered with its invocation's result when that has finished). Its counters are
   its own (`repair_count` and `park_count` start at 0) and its answer is judged by the same done-condition. The ended run is not
   written. A run is continued once: continue the latest continuation to carry on again. A run still under way, a
   cancelled run and a child run are refused. This holds for a run without a mission too. Write a policy for who may
   continue which run. The run continued is read as the actor, and so are its steps, `input`, `variables` and the
   invocations whose results are copied, with the child run where a `delegate` call's report is: one the person may
   not read refuses the continuation, so give whoever may `continue` a run read on its steps too. Hosts generate a migration for the column and its
   unique index (`continued_once`).
   A run that completed on its verdict alone was read by nobody. When your application must not go on without a
   person (merging what the run changed, say), have them call `accept` with the digest of what they read, and check
   that `accepted_digest` is the digest of what you are about to use: a missing one, or another, is not an acceptance.
   The package stores the digest it is given and compares it with nothing, so compute it on the server from what was
   shown, never take it from a client. A run whose content can no longer be read (its key is gone) is not accepted.
   Never read `verdict` for it, not even `verdict["decision"]`, which names no digest. `accept` takes a `completed` run
   only (`decide` a run under review first), from a person acting as themselves, once: a second is refused, the same
   digest included, so a caller that may ask twice reads `accepted_digest` first. It records `accepted_digest`,
   `accepted_by` and `accepted_at` and moves nothing. This holds for a run without a mission too. Write a policy for
   who may accept. Hosts generate a migration for the columns.
7. A spent meter of the envelope makes the run wait on `:limit` (`"envelope_<meter>"`) at its next claim, until
   `extend_envelope` raises it, which queues it again. The raise is for that run alone; what it uses of it counts as
   spent. The deadline is a deadline, as for any run.
8. `write_scope["actions"]` names every target a live run of the mission may call (`AshAgent.Mission.Scope`), and a
   scope that names none allows none. Reads answered in the tool loop and `delegate` need no name; every other call
   does, one that reads through an outside service included. The model is offered only those tools, a call to another
   is refused as `"outside_write_scope"`, and a child is held to the same scope.
9. A term nothing enforces cannot be approved. `write_scope["paths"]` is yours to enforce, in the tools that touch
   files: name the module that does as `path_enforcer` in the `mission` section, or a mission with paths is refused at
   `define` and at `approve`, as is any key but `"actions"` and `"paths"`.
10. `admitted_agents` bounds the agents a run of the mission, and any child of one, may start with `delegate`
   (`AshAgent.Mission.Admission`): a list of `%{"key" => agent_key}`, each with an optional `"version_id"` that admits
   that version alone. `define` keeps it with string keys, sorted by key, and refuses a malformed entry or a key named
   twice. `nil` (the default) admits any published agent, as before the list existed, and leaves the approval digest
   as it was; `[]` admits none. The list is the root run's mission's, so a child that delegates again is held to it.
   A refused agent is `delegation_refused`, `"<key> is outside the agents this mission admits"`. It bounds which
   agents start and nothing else: the write scope, the envelope and the approval already hold every child, whatever
   agent it runs. An entry without a pin admits a version of its key published after the approval, with whatever
   instructions that version has: pin `"version_id"` when an approval must cover one version's instructions only.
   Before you offer a person or a model an agent to delegate to, ask
   `AshAgent.Mission.admits?(mission, agent_key, published_version_id)`, with the run's mission, never the `nil` of a
   mission read that failed (that `nil` means "no mission" and admits any agent); a list `define` would refuse admits
   none. The mission's own agent is admitted only if the list names it.
11. A run without a mission is held to none of this. Neither are `:eval` and `:shadow` runs to the scope: their calls
   never reach a target.
12. A person can review a criterion once a run has been judged, on a resource with the
   `AshAgent.Mission.CriterionReview` fragment, under the rules of `AshAgent.Mission.Review`: accept a `met` criterion
   or one waiting for a person (`review`, which then counts as met); waive one that is not known (`unknown` or
   `stale`) with a written reason, which counts as waived and never as met; never accept or waive `not_met`. Never the
   person who approved the mission, and once per criterion. The fragment's `review` takes the mission, criterion,
   decision and reason; your change locks the mission, reads the criterion's outcome and judged run from your own
   reading, calls `Review.check/4`, and stamps `Review.binding/3` and the reviewer's principal. Count with
   `Review.lapsed?/3` and `Review.counts_as/2`: a review lapses when the criteria lock, the criterion's version or the
   judged run changes, and a lapsed one counts for nothing.

### What you add on the resource

| You add | Why |
|---|---|
| Tenancy and ownership | A mission is its tenant's; its runs read it as their starter |
| Policies | Who may define, approve (people only, and which people), revise, retire (`count_run` is the package's own write and needs no one's access); who may `decide` a run under review, `accept` one that completed, `continue` a run that ended and `extend_envelope` |
| A done-condition | Evidence the rows do not hold (code checks, the files changed), the journeys a change touches, a judge, and the self-check prompt |

## `AshAgent.Workspace`, `AshAgent.ToolCall`, `AshAgent.Checkpoint` and `AshAgent.Objection`

Four fragments for work an agent does in an isolated checkout. Each goes on a resource built from your own base, like
the others, with its own table and `postgres` block.

```elixir
use Ash.Resource, domain: MyClinic.Execution, data_layer: AshPostgres.DataLayer, fragments: [AshAgent.Workspace]
```

1. `Workspace` records a checkout and its lease: `provision`, `mark_ready`, `mark_failed`, `tear_down`. It does not make
   or remove the checkout; your code does, and calls the action to say so. A torn-down workspace never becomes ready
   again.
2. `ToolCall` is the journal of a run's tool calls, one row per call, numbered by `seq`, append-only. `args` and
   `result` are sensitive; seal them if you encrypt at rest. It sits beside `AshAgent.Step`, which holds the
   conversation.
   `symbols` is what an applied edit touched, as `ash:v0:<Module>#<path>` selectors, written by your tool layer with
   the digests. Leave it out when you did not resolve them, or cannot name what was touched: `nil` is "not recorded",
   `[]` is "resolved, none touched", and a reader must show the two apart. It is the writer's claim, not proof, and its
   form is not checked. Past 500 entries, or 512 characters in one, the whole row is refused: write `nil`, never a cut
   list.
3. `Checkpoint` is a numbered, append-only row with a `kind` (`:progress`, `:restart`, `:resume`, `:completion`) and
   seven free-form fields that say where a run stood. A restart is a `:restart` checkpoint, so count those.
4. `Objection` is what a gate raised: `:nudge` (go on) or `:block`. `heed` and `override` resolve it, once; an override
   needs `resolution_note`. Who may override is your policy.
5. None of the four declares tenancy, ownership, policies or relationships.

`AshAgent.Roles.instructions/1` gives plain-text instructions for the roles `:planner`, `:coder`, `:reviewer` and
`:verifier`, with `{{variable}}` placeholders; `AshAgent.Roles.variables/1` lists what a run must supply.
`use AshAgent.Roles.Agent, role: :coder, key: "...", model_profile: "..."` declares a role as an agent in code, with
`AshAgent.Roles.limits/1` as its bound and no tools; a child is started with `delegate`.

`AshAgent.ReviewPacket` holds the pure rules of what an approver is shown (`currency/2`, `evidence/3`, `decisions/2`,
`arguments/3`, `AshAgent.ReviewPacket.EditSet`, `AshAgent.ReviewPacket.Escalation`). Read as the viewer in the host, then
call it; a section that could not be read is incomplete or unknown, never empty or current.

`AshAgent.Install.execution_resources(igniter, domain: ..., repo: ..., base: ..., table_prefix: ...)` writes the four resources
into a host. The package has no mix task (the `mix ash_agent.*` names are another tool's), so the host calls it from its own
`Igniter.Mix.Task`, with `igniter` in its deps. It leaves a module that exists alone and writes no policies and no migration: run
`mix ash.codegen` after it and review the result.

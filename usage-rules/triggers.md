<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent triggers

The package ships no workers. Declare each trigger on your own resource; ash_oban generates the worker and the
scheduler.

## `:execute` on an invocation resource

`request` and `apply_decision` enqueue `:execute` for every row they make ready, inside their transaction, so a
committed ready row always has a job and a rolled-back row never does. The scheduler is the sweep that picks up a
ready row whose job was lost, so keep one.

```elixir
oban do
  triggers do
    trigger :execute do
      action :execute
      where expr(status == :ready and (is_nil(next_attempt_at) or next_attempt_at <= now()))
      read_action :read
      stream_with :full_read
      queue :execution
      scheduler_cron "* * * * *"
      max_attempts 3
      use_tenant_from_record? true
      actor_persister :none
      default_actor MyClinic.JobRunner.actor()
      worker_module_name MyClinic.Execution.Invocation.ExecuteWorker
      scheduler_module_name MyClinic.Execution.Invocation.ExecuteScheduler
    end
  end
end
```

## `:reconcile` on an invocation resource

`mark_outcome_unknown` enqueues it in its own transaction. Its scheduler is the sweep that finds rows whose lease
expired (a worker died) and dispatched rows whose deadline passed, which nothing enqueues.

```elixir
trigger :reconcile do
  action :reconcile
  where expr(
          (status == :executing and lease_expires_at <= now()) or
            (status == :dispatched and deadline_at <= now()) or
            (status == :outcome_unknown and is_nil(resolution_requested_at))
        )
  read_action :read
  stream_with :full_read
  queue :execution
  scheduler_cron "* * * * *"
  max_attempts 3
  use_tenant_from_record? true
  actor_persister :none
  default_actor MyClinic.JobRunner.actor()
  worker_module_name MyClinic.Execution.Invocation.ReconcileWorker
  scheduler_module_name MyClinic.Execution.Invocation.ReconcileScheduler
end
```

## Applying a person's resolution

`apply_resolution` is yours to trigger, like `apply_decision`: a trigger whose `where` says the task you opened for the
row has been decided, and a change on the action that sets `outcome` from it.

### Rules

1. **`action :execute`.** It is a generic action with no transaction: it claims in one transaction, runs the target,
   and completes in another, so no transaction is open while a target calls out. ash_oban does not re-check `where`
   before a generic action runs; the claim does, and a job for a row that is no longer ready ends as `:skipped`
   (or `:stale`, when its target changed since the request).
2. **`actor_persister :none`.** The job runs as the trigger's default actor, never as the requester. The actor the
   target runs as is rebuilt at claim by your `AshAgent.ExecutionIdentity`.
3. **`use_tenant_from_record? true`** on a multitenant resource, so each job runs in its row's tenant.
4. **Keep a `scheduler_cron`.** A trigger with `scheduler_cron false` has no scheduler and nothing sweeps it.
5. **`stream_with :full_read`**, because `where` depends on the time.
6. **Job arguments carry the row's id only**, which ash_oban does by default.
7. Give the default actor authority over the machinery actions (`claim`, `succeed`, `fail`, `defer`, `dispatch`,
   `mark_outcome_unknown`, `mark_stale`, `renew_lease`, `requeue`, `complete_external`, `request_resolution`, `apply_resolution`,
   `apply_decision`, `simulate`, `execute` and `reconcile`) and keep everyone else out of them; a person's grants
   should never reach them.
8. **`:reconcile` is not optional.** A host using AshOban must declare it: without it, a row whose worker died stays
   `executing` for good.

## `:step` and `:recover` on a run resource

`start`, every `record_step` that leaves a run queued, `recover`, `extend` and `AshAgent.Run.Changes.Wake` on the
invocation resource enqueue `:step` in their own transaction; a run left waiting has no job until what it waits on
wakes it. Its scheduler is the sweep for a run whose wake-up was
lost. `:recover` queues again a run whose worker died holding the lease; nothing enqueues it but its sweep.

```elixir
oban do
  triggers do
    trigger :step do
      action :step
      where expr(needs_step)
      read_action :read
      queue :agents
      scheduler_cron "* * * * *"
      max_attempts 3
      worker_opts unique: [period: :infinity, states: [:available, :scheduled, :retryable]]
      use_tenant_from_record? true
      actor_persister :none
      default_actor MyClinic.JobRunner.actor()
      worker_module_name MyClinic.Execution.Run.StepWorker
      scheduler_module_name MyClinic.Execution.Run.StepScheduler
    end

    trigger :recover do
      action :recover
      where expr(status == :running and lease_expires_at <= now())
      read_action :read
      stream_with :full_read
      queue :agents
      scheduler_cron "* * * * *"
      max_attempts 3
      use_tenant_from_record? true
      actor_persister :none
      default_actor MyClinic.JobRunner.actor()
      worker_module_name MyClinic.Execution.Run.RecoverWorker
      scheduler_module_name MyClinic.Execution.Run.RecoverScheduler
    end
  end
end
```

### Rules for runs

1. **`action :step`** is a generic action with no transaction: the claim, each record and the model call between
   them are separate, so no transaction or row lock is held across the call. ash_oban does not re-check `where`
   before a generic action runs; the step reads the run with `needs_step` and claims it, and a job with nothing to do
   ends as `:skipped` without a model call.
2. **`:step` is unique while a job waits, not while one runs.** ash_oban's default (`states: :incomplete`) counts
   the executing job, so a step whose tools were in-loop reads, which records the run queued from inside its own job,
   would have its next job dropped and wait for the sweep. Leave `:executing` out of the unique states; the claim
   decides between two jobs, and the loser ends as `:skipped` before any model call.
3. **`:recover` keeps ash_oban's default lock**: it is a plain database transition. On a host that takes a lock of its
   own with every write (an audit log written in order), set `lock_for_update? false` on every trigger of these
   resources: ash_oban would lock the row before your lock, and the package takes yours first, always. Give the
   resource an `optimistic_lock` then, which refuses a write from a row that moved on.
4. The same rules as for invocations: `actor_persister :none`, `use_tenant_from_record? true`, a `scheduler_cron`
   kept on purpose, job arguments carrying the row's id only.

## Your own actions on a host that encrypts content

Where you seal a field of a run, a step or an invocation ([fragments.md](fragments.md)), an error is named by its type
(`AshAgent.Sealed.Error`): for every caller of `step`, `execute` and `reconcile`, and for any other action when a
trigger runs it.

1. **An update of yours on the run or invocation resource needs nothing**, when it has `require_atomic? false`:
   `AshAgent.Sealed.NameErrors` is on every write of both resources, and acts only when a trigger runs it. The errors of
   an action that must be atomic stay as they are.
2. **A generic action of yours** wraps its body:
   `AshAgent.Sealed.reported(input.resource, fn -> ... end)`.
3. **On another resource of yours** that handles the same content, use `AshAgent.Sealed.reported/2` with the run
   resource, in an `Ash.Changeset.around_transaction/2` hook for a write. The change does nothing there, and neither
   does `reported/2` when it is given that other resource: only a run or an invocation resource says what is encrypted.
4. **Do in a hook what may raise.** What a change raises while the changeset is built ends the action before the
   package sees it: read and call out from `before_action`, `before_transaction` or `after_action`, and report a refusal
   with `Ash.Changeset.add_error/2`.

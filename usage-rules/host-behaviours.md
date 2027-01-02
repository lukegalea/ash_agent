<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AshAgent host behaviours

The package calls these instead of reading your actors, grants or keys. Name your implementations in the
`invocation` section of the resource that includes `AshAgent.Invocation`, and `AshAgent.Runtime` in the `run` section
of the resource that includes `AshAgent.Run`. Tool programs have their own, `AshAgent.Program.Host` and
`AshAgent.Program.Journal` (programs.md).

## `AshAgent.ExecutionIdentity`

```elixir
@callback principal_for(actor, context) :: {:ok, principal} | {:error, term}
@callback actor_for(invocation) :: {:ok, actor} | {:error, term}
@callback principal_of(actor) :: {:ok, principal} | :error
# optional: the actor a live request is prechecked as, from the row not yet stored
@callback precheck_actor(request) :: {:ok, actor} | {:error, term}
# for agent runs (optional callbacks; required once a resource uses AshAgent.Run):
@callback run_principal(actor, agent_version, context) :: {:ok, principal} | {:error, term}
@callback requester_for(run) :: {:ok, actor} | {:error, term}

# principal:
%{type: :person, id: person_id}
%{type: :automation, id: name, on_behalf_of: person_id | nil, agent: agent_key | nil}
```

1. `principal_for/2` runs when an invocation is requested and names who it will run as. Return an error for an actor
   that may not request work (a request with no principal is refused, not recorded).
2. `actor_for/1` runs at every claim. Build the actor afresh from current grants: authority is what the principal holds
   when the work runs, not what it held when it was asked for. Return an error when the principal no longer has
   authority; the row fails as `:denied` and its target never runs.
3. Never return a more privileged actor than the principal, and never fall back to a system actor.
4. An automation principal acting for a person may do only what both its own grants and that person's allow. Rebuild
   both at every claim and refuse when either has lost the authority (or when the person may no longer start the
   agent). Every field of the principal is part of its identity, so `invoke` never hands one person's row to another.
5. Return a plain atom as the reason (`:inactive`, `:start_grant_revoked`): the row records it as
   `"no_authority: <reason>"`. Any other reason is recorded as `"no_authority"`.
6. `principal_of/1` is the inverse of `actor_for/1`: given an actor `actor_for/1` built, it names the principal that
   actor runs as, read from the actor alone and without a query. Return `:error` for any other actor (a system actor,
   a request's actor that is not one you built). `AshAgent.Validations.Governed` uses it to check that a governed
   action runs as its invocation's principal, so it must tell an automation acting for a person from that person.
7. The row's `delegation` column holds the principal in RFC 8693's `act` shape
   (`AshAgent.ExecutionIdentity.delegation/1`), for readers outside the package. It is informational.

8. `run_principal/3` runs when a run starts. Decide there whether the actor may start this agent at all (a start
   grant per agent key) and read the version's publish-time `authority`: the requester runs as themselves, or as the
   named automation principal acting for them. Return an error to refuse the start.
9. `actor_for/1` is also called with the run row at every step: the same rules as at a claim. Re-check the start
   grant there too, so revoking it stops a run before its next model call.
10. `requester_for/1` builds the actor that requests a run's tool calls through `invoke`: the person who started the
    run, in the form your `principal_for/2` maps to the run's `executing_principal`. The run refuses a tool call whose
    invocation would run as anyone else.

## `AshAgent.Approval.Authority`

```elixir
@callback posture(tenant) :: {posture, ends_at | nil}
@callback holders(tenant, role) :: [person_id]   # everyone who holds or has ever held the role
@callback administrator_role() :: atom
@callback operator?(actor) :: boolean
```

1. Name it as `authority` in the `invocation` section (required). It answers facts about your people for the
   approval-posture rules (`AshAgent.Approval.Posture`); the package never reads your people, roles or tenants
   itself. Name the same module, with your `AshAgent.ExecutionIdentity`, in the `approval_posture` section of
   the resource that includes `AshAgent.Approval.PostureFragment`.
2. `posture/1` is asked at `apply_decision` and at every `claim` of an approved row. Answer `:standard` unless
   you stand behind the posture; an end date that has passed reads as `:standard` anyway.
3. `holders/2` is everyone who holds **or has ever held** the role: the set the lowering rule needs (is this
   the only administrator there ever was?) and the set the small-team rule asks about (does the approver role
   have holders at all?). Whether an approver holds a role *now* stays with your policies, as it is today.
4. `administrator_role/0` names the role whose holders approve when the approver role has none, and the role
   the posture-change rules are about.
5. `operator?/1` names a platform-level operator: one who may set any tenant's posture, raising or lowering.
6. No callback takes an actor: these are facts, not authority checks. Who may call the actions that use them
   is your policies.

## `AshAgent.Runtime`

```elixir
@callback loop_options(agent_version, run, caller) :: {:ok, keyword} | {:error, term}
@callback around_step(run, fun) :: result   # optional
@callback prepare_messages(run, messages) ::  # optional
            {:ok, messages} | {:fail, class, code, reason} | {:park, blocked_on, reason}
```

1. `loop_options/3` returns the tool loop's `:model`, `:req_llm` and `:req_llm_opts` for the version's
   `model_profile`. Route the call through a module that applies your model policy and records the call, and name the
   record with `caller` (`"run:<run id>:<step seq>"`). Return an error for a profile an agent may not run on now; the
   step makes no call.
2. The step sets everything else: system prompt, tools, approval rule, actor, tenant and `max_iterations: 1`. Do not
   return them.
3. `around_step/2` wraps a whole step: restore the run's correlation id and trace context there.
4. `prepare_messages/2` answers before each model call: the messages to call with (`AshAgent.Loop.prepare_messages/2`
   is a ready answer), a failure, or a park. The guards of that answer count identical calls, reads and failing
   reruns since the last `:user` message, so the note of a `resume` or a `continue` starts them again; a user message
   your own callback adds before it calls them does the same. Park a run a person could put right (`{:park, :needs_person, reason}`): it waits
   on `:needs_person` with `reason` in `blocked_reason`, takes no step until a person calls `resume` (with a `note` that
   becomes its next user turn, or without), and its time parked does not count against its deadline. Past the `run`
   section's `max_parks` a park fails the run with `"park_limit"`; a child run fails with `"park_in_child"`. A sweep of
   your own that fails waiting runs past their deadline leaves alone what `AshAgent.Run.person_held?/1` says a person
   holds (`:review`, `:needs_person`).
   `reason` is a string, or an `AshAgent.Run.Park` with a `kind` (`:environment_broken`, `:capability_missing`,
   `:test_looks_wrong`, `:scope_must_change`, `:other`), a `detail` and optional `evidence` references: use it when you
   know the kind, so a screen need not parse prose. If any of it is a model's words, build it with
   `AshAgent.Run.Park.new/1` and handle its error; a payload that does not fit fails the run. Never act on a kind by
   itself: a person changes the scope, the check or the environment, and then resumes.
5. To export spans, attach a `:telemetry` handler to `AshAgent.OpenTelemetry.events/0` (a claimed step, a claimed
   invocation's execution) and start each span from `AshAgent.OpenTelemetry.step/3` or `tool/1`, ending it with
   `status/2`. The names follow the GenAI semantic conventions at the version `AshAgent.OpenTelemetry.version/0`
   pins. Do not add instructions, messages, tool arguments or results to these spans.

## `AshAgent.Mission.DoneCondition`

```elixir
use AshAgent.Mission.DoneCondition   # the staged check, every callback below overridable

@callback check(run, mission, output, opts) :: {:ok, verdict} | {:error, term}
@callback self_check_prompt(run, mission) :: String.t() | nil          # default nil
@callback evidence(run, mission, output, opts) :: {:ok, term} | {:error, term}
@callback evidence_opts(run, mission, opts) :: keyword                # default []
@callback evaluator() :: module | nil       # default AshAcceptance.AgentRun.Criterion when loaded
@callback journeys(run, mission, observed, opts) :: {:ok, [entry]} | {:error, term}  # default {:ok, []}
@callback judge(criterion, run, mission, opts) :: entry               # default insufficient
@callback lease_for(run, mission) :: non_neg_integer()   # ms the check may take; default the claim's lease
```

1. The staged check runs observed criteria (deterministic, over `evidence/4`), then `journeys/4`, then `judge/4` for
   criteria without `"observe"`; a later stage runs only when the earlier found nothing `not_met`.
2. The default evidence reads the run, its steps and its invocations into `AshAcceptance.AgentRun.Records`, reached
   by name at run time: this package does not depend on it. Add what the rows do not hold with `evidence_opts/3`
   (`checks:`, `changes:`, `tree:`); run those checks yourself, outside the agent's tools.
3. A verdict entry is `%{"id", "version", "verdict", "reasons", "stage"}`, with the acceptance verdict vocabulary
   (`AshAgent.Mission.Verdict`). Anything outside it, an error or a raise is `insufficient`: never a pass.
4. A judge may add `cited`, `judged` and `ledger` to its entry. They are stored as the judge's own account: never read
   them as checked. Return `"cited" => []` when it cited nothing and leave the key out when you do not know. Each is kept
   within 32,768 bytes of JSON, whole items only, and `cut` in the entry names what was left out; keep the full
   material in the judge's own ledger.
5. To explain why a check could not run, return `{:error, reason}`: its text is the reason the person reads. What is
   raised is recorded as its exception's type only, because its message may quote a check's output.

## `AshAgent.FailureClass` (a protocol)

```elixir
defimpl AshAgent.FailureClass, for: MyClinic.Gateway.Error do
  def classify(%{reason: :rate_limited}), do: {:transient, "rate_limited"}
  def classify(%{reason: :timeout}), do: {:indeterminate, "timeout"}
  def classify(%{reason: reason}), do: {:permanent, to_string(reason)}
end
```

1. Implement it for each error type of yours that a target can return. Unimplemented, an error is classified by the
   Ash error it is wrapped in: forbidden is `:denied`, invalid is `:rejected`, anything else `:permanent`.
2. Return `:transient` only when the call certainly did not take effect (refused before it was processed, such as a
   rate limit). A timeout or a dropped connection after sending is `:indeterminate`: the effect may have happened.
3. The code is stored in `error_code` and shown to operators; keep it short and stable, never a message with data in
   it.

## `AshAgent.DigestKey`

```elixir
@callback digest_key(invocation) :: {:ok, binary} | {:error, term}
```

1. Return the HMAC key for the row's `args_digest`. It is called with the stored row, or with the row about to be
   inserted after every change of the request has run, so a column your own change sets on `request` is there.
2. If you encrypt content per subject, derive the key from that subject's key, so destroying the subject's key also
   makes the digest unrecomputable.
3. The same row must always give the same key: `invoke` compares a new request's digest with the stored one.

## `AshAgent.Execution.Source`

```elixir
@callback read(scope, opts) :: {:ok, rows, next_cursor | nil} | {:error, term}
@callback to_entries(rows) :: [entry]

# scope: %{correlation_id: id | nil, refs: MapSet.t("<type>:<id>")}
# opts:  actor:, tenant:, limit:, after: cursor | nil
```

1. Implement one source per kind of record a reader follows an execution through: invocations, runs and their
   steps, approval tasks, process events, decision evaluations, model calls, judgments. Keep the list of sources in
   your application (a registry), and combine their entries in your own view.
2. Read through the resource's own read action, **as the viewer**, with the actor and tenant you are given. Never read
   with authorization off: a row the viewer may not read must not appear, and must not be counted.
3. Read the rows that carry the scope's correlation id or point at one of its references
   (`AshAgent.Execution.Source.ids/2`). With nothing to match, read nothing and return `{:ok, [], nil}`.
4. Read at most `limit` rows, after the `after` cursor, in a stable order (a timestamp, then the primary key), and
   return the cursor of the next page or `nil`. A long trace must never become an unbounded read.
5. Return `{:error, reason}` when the read fails. The host's view reports it for that source; an error is never
   "nothing happened".
6. Build entries with `AshAgent.Execution.Source.entry/1`. Map statuses through `AshAgent.Execution.Status`
   (`invocation/1`, `run/1`), or to one of its six values for a lifecycle of your own; anything you cannot place is
   `:uncertain`, never `:succeeded`.
7. Keep sealed content out of entries: no arguments, results, messages or judged text in `summary`. Set `recorded?`
   to `false` when the record's content was erased or its telemetry never arrived.

## Lineage of what an agent produced

When an action an agent run calls records something (a finding, a judgment, a verification), stamp it with
`AshAgent.Lineage.from_context(input.context)` (or `changeset.context`). It names the run, step, tool call and
invocation, or only the run for a direct governed read, and is `nil` outside an agent run. Do not parse
`invocation_key` yourself: its form belongs to the package.

## `AshAgent.VerifyWith.Judge` and `AshAgent.VerifyWith.Recorder`

```elixir
@callback verify(criterion, evidence, opts) :: {:ok, %{"verdict" => v, "reasons" => [..], "cited" => [..]}} | {:error, term}
@callback record(entry, source) :: any   # source: the Ash.ActionInput, or %{actor, tenant, context} for a tool result
```

1. Declare a verifier on the action with `prepare {AshAgent.Preparations.VerifyWith, question: ..., against: [...]}`,
   not in the action's `run`: it must see the result after the action succeeded. To judge a tool's result before an
   agent run's model reads it, declare `verify_with` in the action's effects declaration instead
   (`AshAgent.Run.ToolResult`).
2. A judge answers only with the four verdicts. Never return `met` for an answer you could not check: unknown is
   `insufficient`. What it raises is recorded by type only: return `{:error, "why"}` to say more, and never quote the
   result in it.
3. Keep the verifier advisory unless a person or a deterministic check owns the consequence: route low verdicts to a
   review action rather than failing the action.
4. Record entries in your own store through a recorder; the package keeps none.

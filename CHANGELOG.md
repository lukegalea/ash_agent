<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# Change Log

All notable changes to this project will be documented in this file.
See [Conventional Commits](https://conventionalcommits.org) for commit guidelines.

<!-- changelog -->

## [Unreleased]

Nothing has been released yet.

- On a host that encrypts content, an error is named by its type (`AshAgent.Sealed.Error`), and its stack shows arities: of the `step`, `execute` and `reconcile` actions for every caller, of every other action of the run and invocation resources when a trigger runs it (`recover`, `request_cancel`, `apply_decision`, `provide_info`, `apply_resolution`, a host's own), and in the `:exception` events of a step and of a call. An update called in any other way returns its errors in full. A stale record and the errors `ash_oban` looks for are unchanged, as is every error on a host that encrypts nothing. `AshAgent.Sealed.encrypts?/1` is `false` for a resource that is neither a run nor an invocation; it was `true` for any.
- `decide` with `:repair` works on a host that encrypts a run's `output`; it was refused, since the answer was cleared as an attribute the host no longer has. A host may now encrypt `variables`, `blocked_reason`, `park_evidence` and `verdict` too: parking, `resume`, `request_cancel`, `record_step`, `decide`, `continue`, `start`, `delegate` and the default evidence of a done-condition read and write them through `AshAgent.Sealed`. A value that nothing would seal is refused, not dropped. No migration, and nothing changes for a host that encrypts none of them.
- A run, invocation or mission resource that encrypts an attribute the package reads as one gives a compiler warning that names it (an error with `--warnings-as-errors`).
- `continue` asks for read on the steps of the run it continues as well as on the run: the steps, `input`, `variables` the results of the calls it answers and the child run a delegated call started are read as the actor, and a continuation that would copy something the actor may not read is refused instead of shortened. A host whose policies let a person `continue` a run without reading its steps has to grant that read. Hosts without policies see no change.

- `accept` refuses a run whose `input`, steps or `output` can no longer be read because the host's key for them is gone. The docs say what was true already: the package compares the digest it is given with nothing, so the host computes and compares it.

- What a host encrypts is not repeated in the clear: where `blocked_reason` is encrypted the log lines and the `reason` of the `:park` and `:fail_fast` events leave it out. A host that encrypts any content of its runs, steps or invocations gets an error named by its type only, in every log line that could quote content (a raised model call, a raised tool call, a refused step write, an unsettled budget, a lease not renewed, no model to call); the `result` of the `[:ash_agent, :run, :step, :stop]` and `[:ash_agent, :invocation, :execute, :stop]` events holds an `AshAgent.Sealed.Error` that names the type of the exception and keeps nothing else of it, so a handler that matches on the exception itself has to read its `type`. The `error.type` of a span (`AshAgent.OpenTelemetry.status/2`) is unchanged. Stack traces logged without their message show arities and not arguments. The conversation `continue` carries is no longer shown when its changeset is inspected.
- A mission can name its own done-condition (`done_condition`), which decides its runs instead of the run resource's. A host lists the done-conditions a mission may name (`done_conditions` in the `mission` section); any other name is refused when the mission is defined and when it is approved, and a host that lists none lets a mission name none. The approval binds the name. It is stored as text and looked up when used, so a mission whose module was renamed or removed still loads, lists and retires, and its run waits on a person with an `insufficient` verdict. **Hosts generate a migration** for the new `text` column on their mission table; a host that already has the column needs no other.
- A run's verdict and the verdict event record which done-condition decided, and whether the mission or the run resource named it.
- A done-condition that exits or throws, or whose `self_check_prompt/2` or `lease_for/2` raises, gives an `insufficient` verdict and a person decides, where the step crashed.
- When one criterion's judge, an evaluator, `evidence/4` or `journeys/4` exits (a call that timed out) or throws, the other criteria keep their results, as when it raises: a criterion that is `not_met` still gets its repair turn. The reason names the criterion and the type (`the check of AC-2 exited: timeout`), never the value.
- A `lease_for/2` that returns anything but a whole number of milliseconds from 0 to `AshAgent.Mission.DoneCondition.max_lease_for/0` (a day) leaves the run to a person, where it failed the run. `nil` is the default lease.
- A module in `done_conditions` that does not implement `AshAgent.Mission.DoneCondition` gives a compiler warning when the mission resource is compiled (an error with `--warnings-as-errors`). A mission that names it is still refused when it is defined, approved and checked. The list adds no compile-time dependency on its modules.
- A done-condition that ends the step's process (a linked task that raises) or outlives its lease no longer has the model asked again without end: after three answers in a row with no verdict, the run waits on a person with the last answer and an `insufficient` verdict, and no model call is made. The model was asked again after every recovery, up to the run's own limits. No migration. The verdict names how many answers there were. A worker stopped during a check counts as one of them, and a run that reaches its `max_steps` first waits on `:limit` without the answer, which is in its journal.
- A map that only looks like an exception, returned or exited with by a stage of the done-condition, costs its own criterion and no other.
- A blank `done_condition` given to `define` is refused, where it was stored as none.
- A NUL in a done-condition's reason, or in a self-check prompt, no longer fails the run: the turn that quotes it is stored with the NUL shown as `\u0000`, as the answer and the verdict are, and the run keeps its repair turn.
- What a judge returns in `cited`, `judged` and `ledger` is made storable before the verdict is written (`AshAgent.Storable.data/1`: a tuple is its `inspect/1`, a struct without a usable JSON form is stored as its type name, bytes that are not text are U+FFFD), where a tuple or invalid UTF-8 failed the run, and is kept within 32,768 bytes of JSON each. What did not fit is named in the entry's `cut`; no verdict changes by it.
- A verdict no longer fails its run for what the database refuses or cannot hold: what is nested more than 100 levels deep, a number of more than 1,000 digits and what comes after about 8 MB are left out, with a text in their place. The size is counted while a term is read, so a small term that repeats itself is not written out in full first.
- A done-condition's reason or key that is not text (a tuple, say) is made text; it turned a `not_met` into `insufficient`.
- When a stage of the done-condition raises, its reason names the exception's type and no longer its message, which may quote what the check was reading. An exception a judge returns as `{:error, exception}` still reads as its message.
- An empty `cited`, `judged` or `ledger` is kept in the entry: it says there was nothing, where an absent one was not recorded. `AshAgent.Mission.Verdict` documents the entry.
- The loop guards (`AshAgent.Loop.Guards`) count identical calls, reads and failing reruns since the last user turn, not over the whole conversation, so a run resumed or continued with a person's note is no longer stopped again before the model reads it. Unchecked edits and debug prints are still read over the whole conversation.
- A run failed as `"park_limit"` keeps the reason of the park that was one too many in `blocked_reason`.
- A park's text that is too long for `blocked_reason` is cut after a whole word, not in the middle of one.
- A review action that `AshAgent.VerifyWith` routes to and that exits or throws no longer fails the action whose result was judged: the result is returned, and the entry is recorded with `routed` naming the type (`failed: exit, :timeout`), as when it raises. It failed the action and recorded nothing. In a transaction the two share it still does, so that nothing the review action wrote is kept; one that raises there now does too, where its rows were kept and `routed` said that it failed.
- `AshAgent.VerifyWith` records the type of what a judge, a route or a recorder raised and no longer its message, which may quote what was judged; of another term a judge exits with or returns it records an atom or a tuple's leading atom, and nothing else. A reason a judge returns as a text or as an exception of its own is recorded as it gives it; an Ash error is named by its type.
- `delegate` tells the model its limits: each amount's description says the most is 40% of what is free and to leave it out to give that, and a refusal for asking too much says to call again with less or leave it out. The descriptions are in the tool's schema, so the digest of a `delegate` target changes: an agent version that holds it must be published again.
- The usage rules say how to declare and run a tool program (a new `programs` sub-rule) and how the provide seam works, and are brought up to date on `changes_access?`, `migration?`, `asks_when_tainted?`, cached prompt tokens and the park telemetry.
- A call that is not live to a target whose declared need nothing provides now ends `failed` / `:denied` / `"not_provided"`, as documented. The refusal could not be saved (its details were text where the attribute is a map), so executing the row returned an error and left it `ready`. The details are `%{"errors" => [%{"message" => _}]}`, as every other refusal's.
- A tool program with a map whose result nothing reads no longer fails with `MissingResultError`. Reactor's async executor drops the result of a step nothing depends on, and a map needs its own to go on to its next batch. The program's return now waits for such a map; every other program compiles as it did.
- Configuration is read through `ScopedEnv.get_env/3` ([scoped_env](https://github.com/lukegalea/scoped_env)), which is `Application.get_env/3` outside a test build. A host whose test build sets `config :scoped_env, process_overrides?: true` can set `:open_lineage`, `:open_lineage_run_facets` or `AshAgent.VerifyWith`'s settings for one test with `ScopedEnv.Test.put_env(:ash_agent, key, value)`, so that test can run async.
- Added the `AshAgent.Workspace`, `AshAgent.ToolCall`, `AshAgent.Checkpoint` and `AshAgent.Objection` fragments, and `AshAgent.Roles`: instructions for the planner, coder, reviewer and verifier roles, with their variables.
- Added `edits` to the effects declaration: the resources an action may write through other actions. `AshAgent.Effects.Footprint` derives an action's write footprint (own resource, `manage_relationship` destinations, declared edits), observes the writes a function makes through Ash actions, and checks them (`assert_within!/5`). The invocation executor emits `[:ash_agent, :footprint, :undeclared]` telemetry for a write outside the footprint and never refuses it; the `invocation` section gains `footprint_machinery`. A declaration without `edits` keeps its digest. A write is listed with its action's own type, so a soft-deleting destroy that runs as a bulk update reads as a destroy.
- Added `AshAgent.Run.Readings`: the gatherer of the facts `AshAgent.Run.Reading` reads, as the person asking, over the host's run, step and invocation resources, in a fixed number of queries. A host names its resources, its limits, how a call's wait on a task is read (`tasks`) and what its base calls its timestamps (`fields`). A run resource without `AshAgent.Delegation` is read alone.
- A person can continue a run that completed or failed (`continue`, a create action on the run fragment): a new run that carries on from it, with the person's note as its next user turn, which the action returns. `completed` and `failed` stay final: the run continued is not written, and its status, answer, verdict, journal, tool calls and lineage events stand. The new run names it in `continued_from_id`, pins its version, works under its mission (still approved for that version) about its subject, with its mode, fixtures, variables and taint, and its journal is the ended run's conversation followed by the note; a tool call the ended run never read the result of is answered with its invocation's result when the invocation has finished (checked as a step checks it), and as having no known outcome otherwise. Its answer is judged by the same done-condition, and it has its own counters (`repair_count` and `park_count` start at 0), budget, deadline, lineage `START` and children. A run is continued once: a second `continue` of the same run is refused, and the identity `continued_once` on `continued_from_id` refuses the second of two that race. A run that is queued, running, waiting or cancelled, a run another run started, an empty note and anyone but a person acting as themselves are refused. The run fragment gains `continued_from_id` and its identity: hosts generate a migration for the column and its unique index, and say in their policies who may `continue` which run.
- Added the `AshAgent.Evidence` fragment (what a run's done-condition read, one row each time it was gathered, with the code tree the checks ran on or nil) and the `AshAgent.Span` fragment (a finished span in OpenTelemetry's shape, with `record` and `for_trace`).
- Added `AshAgent.Install.execution_resources/2`, an Igniter helper a host's own task calls to write those four resources on the host's own base. `igniter` and `sourceror` are now optional dependencies.
- Added `AshAgent.ReviewPacket`, `AshAgent.ReviewPacket.EditSet` and `AshAgent.ReviewPacket.Escalation`: the pure rules of what a reviewer is shown about an invocation that waits for approval (target, arguments with sensitive inputs named and never shown, currency, evidence and decisions that say "incomplete" and never "none" when a source could not be read, due, escalation, questions) and of a run's edit set (coverage reasons, footprint flag, write scope, keyed digest). They read nothing: a host reads as the viewer and hands the facts in. See the review packet topic.
- Added `AshAgent.Roles.Agent`, `AshAgent.Roles.limits/1` and `AshAgent.Roles.declaration/3`: the four roles as agents declared in code, with the role's instructions and a bound that suits it. The host names the key and its model profile. A role is started as a child run with `delegate` (`AshAgent.Delegation`).
- Added `digest_before` and `digest_after` to `AshAgent.ToolCall`: what a call changed, digested by the host before and after it ran. A host that already installed the fragment regenerates its migration.
- A run can be parked for a person. `c:AshAgent.Runtime.prepare_messages/2` may answer `{:park, blocked_on, reason}` (`blocked_on` one of `AshAgent.Run.park_reasons/0`: `:needs_person`): the step ends before any model call, the run waits on `blocked_on` with `reason` in `blocked_reason`, its lease released, and nothing claims it until a person resumes it. `resume` lifts the park, moves `deadline_at` on by the time spent parked, and takes an optional `note`, appended as the run's next user turn as `decide :repair` appends a reviewer's (one code path for both); a note is refused on a `running` run, on one waiting on its tool calls, and on one waiting on `:review` (a reviewer's note goes through `decide :repair`). A `resume` is filtered on the `park_count` it read, so one read before a later park is refused as a stale record. A park starts `claims_since_turn` over, and `request_cancel` clears `blocked_reason` and `parked_at` with `blocked_on`. Without a note, and on a paused run, `resume` is unchanged. `park_count` counts parks, and past the `run` section's `max_parks` (default 3) a park fails the run as `:permanent` with `"park_limit"`; a child run (`AshAgent.Delegation`) fails with `"park_in_child"` instead of parking. `AshAgent.Run.person_held/0` and `person_held?/1` name what only a person takes a run off (`:review`, `:needs_person`), for a host's own deadline sweep. `AshAgent.Execution.Status.run/1` reads a parked run as `{:waiting, :needs_person}`, `AshAgent.Run.Reading` as waiting on a person, and the step emits `[:ash_agent, :run, :park]`. The run fragment gains `blocked_reason`, `parked_at` and `park_count`: hosts generate a migration for the columns.
- A mission can bound the agents its runs may delegate to: `admitted_agents` on the mission fragment, a list of agent keys, each with an optional pinned `version_id` (`AshAgent.Mission.Admission`), set by `define` like the write scope and kept with string keys, sorted by key. `delegate` refuses an agent the root run's mission does not admit (`"<key> is outside the agents this mission admits"`), a pinned agent at any other version, and every agent when the list is `[]`; a child that delegates again is held to its root's list. The list is part of the approval digest (`AshAgent.Mission.Approval`), so a change to it after approval stops the mission's runs as a change to the write scope does. `nil`, the default, admits any published agent and leaves the digest as it was, so existing missions and their approvals are unchanged. `AshAgent.Mission.admits?/3` answers the question for a host before it offers an agent to delegate to, and `AshAgent.Mission.Authority.admitted_agents/2` resolves a run's list through its root. The bound covers which agents start, nothing else: the write scope, the envelope and the approval already hold every child. The mission fragment gains `admitted_agents`: hosts generate a migration for the column.
- Tool programs are typed by the Ash actions behind their tools. `AshAgent.Program.run/3` and `preflight/2` take `:actions`, tool name to `{resource, action}`; a generic action's `returns` and `constraints` are its tool's output type, and its inputs the types of the tool's `args` (`AshAgent.Program.Types`). A step that cannot take what an earlier one gives (another kind, a field that is not declared, one named type for another) refuses the program before anything runs. The verdict gains `unknown_outputs`, the tools whose output is not declared, and `unverified`, every reference nothing proves: neither is a match, and neither refuses the program unless the host's `gate/2` does. While a program runs, a tool's answer is held to its action's declared type and then to the action's `result_checks`, so an action whose answer can mean failure (`{"ok": false}`) declares it with a check that refuses it, and the step fails instead of feeding the next. A refused answer is journaled, so its effect is never repeated, unless the action is declared read-only or idempotent. Without `:actions` programs run as they did, and the verdict reports every tool as unknown.
- An invocation can tell its target the mode it runs in. A target that reaches a provider only when `context.execution_context` says the call is live, as an `ash_operations` operation does, was refused through every invocation, because the executor passed no such thing. The `invocation` section gains `pass_execution_context?`: set to `true`, the target and its `reconcile_with` lookup get the row's mode (`:live`, `:eval` or `:shadow`). It is off by default, so such a target is still refused until the host turns it on; nothing else changes, and no migration is needed.
- A person can accept a run that completed (`accept`, an update action on the run fragment), bound to the digest of what they read. A run its done-condition finds `met` completes with no person having read it, and nothing recorded that one later did. `accept` takes a required `digest` (never blank, at most 128 characters; the host computes it) and records `accepted_digest`, `accepted_by` (the person's principal) and `accepted_at`. Only a `completed` run is accepted, by a person acting as themselves, once: a second acceptance is refused, of the same digest or another, as is the later of two at once, and no action changes or clears it. It changes nothing else of the run, queues no step and emits no event. `decide` is unchanged and is not this record: a run it completed is accepted with `accept` too. No verdict counts as an acceptance. The run fragment gains the three columns: hosts generate a migration for them, and say in their policies who may `accept`, since a policy that already allows every update allows this one.
- A park can say what kind of help the run needs. The third element of `{:park, blocked_on, reason}` may be an `AshAgent.Run.Park` instead of a string: a `kind` (`:environment_broken`, `:capability_missing`, `:test_looks_wrong`, `:scope_must_change` or `:other`), a `detail` (required, cut at 2,000 characters) and optional `evidence` (at most 20 references of at most 500 characters). The run keeps `detail` in `blocked_reason`, as it keeps a string, and the others in `park_kind` and `park_evidence`, until `resume` or `request_cancel` clears them. They are a claim for a person to read: no kind widens a scope, changes a verdict or resumes a run, and none of it is put in the run's conversation. A payload that does not fit fails the run as `"prepare_messages_invalid"`; `AshAgent.Run.Park.new/1` checks one first. A string works as before, and leaves both new fields nil. `[:ash_agent, :run, :park]` gains `kind`, and its `reason` is now the text as stored (cut at 2,000 characters). A reason that holds a NUL or bytes that are not text now parks the run, where the write failed it. The run fragment gains `park_kind` and `park_evidence`: hosts generate a migration for the columns, and an action of their own that ends a parked run clears them too.
- Added `symbols` to `AshAgent.ToolCall`: the code symbols the writer says an applied edit touched, as selectors such as `ash:v0:MyClinic.Referrals.Referral#actions/accept`, so a review page can read a change set by symbol. `nil`, the default, means not recorded; `[]` means the writer resolved them and the call touched none. It is what the writer claimed, not proof, and the package does not check a selector's form. At most 500 entries of at most 512 characters: more refuses the row, so a writer with more leaves it `nil`. Rows already journaled, and hosts that never write it, read `nil`. The tool call fragment gains `symbols`: hosts generate a migration for the column.

Requires Elixir 1.20 or later.

### Breaking changes:

- **Prompt tokens a provider read from its cache no longer count against a budget.** A call whose usage says its input
  tokens include its cached reads (`input_includes_cached: true`, with `cached_tokens`) is charged its input less those,
  never less than zero, in `budget_spent`, in a mission's `max_prompt_tokens`, in a run's `envelope["prompt_tokens"]` and
  in what a child run is charged (`AshAgent.Run.Budget`). Until now they counted at face value, so a run that sent its
  conversation with every call reached any cap by its number of calls. Usage that has no cache fields, counts cached
  reads apart from its input, or does not say, is charged as before; what a call writes to the cache is always charged.
  `prompt_tokens_used` keeps the provider's total, and the new `cached_prompt_tokens_used` says how much of it the cache
  answered: **hosts generate a migration for the column.** A budget sized to leave room for cached reads now lets a run
  do much more work, and `budget_spent` is less than `prompt_tokens_used + output_tokens_used` by the cached reads: size
  budgets again when you upgrade. A run under way keeps what it was charged and is charged the new way from its next
  call.

- A mission's `max_prompt_tokens`, `max_output_tokens` and `max_tool_calls` are what all its runs may use between them,
  not what each may (`AshAgent.Mission.Account`). A run is given what is free when it starts, holds it until it ends, and
  gives back what it did not use; a start with nothing free is refused. Until now every run was given the whole envelope
  again. **A mission with a meter has one run at work at a time**: a host that starts several at once defines a mission for
  each. Runs that ended before you upgrade count as spent, so a mission used again and again may have nothing left:
  approve it again with a larger envelope. A cancelled run keeps its lease until its worker's call is settled or the
  lease ends, because what that call used is not known before. The mission fragment gains `runs_started` and the action `count_run`: hosts generate a migration for the column.
- A run is held to its mission's approval at every call, not only when it starts. A live run may call only the targets
  its mission's `write_scope["actions"]` names, as its children already could: **a mission whose scope names no action
  now allows no call but in-loop reads**, where before the scope was recorded and only children were held to it. Before
  you take this version, list your approved missions whose runs call anything, and define and approve them again with
  the actions they need. Retiring a mission, or revising what its approval bound, stops its runs and their children at
  their next call; until now a run under way carried on. That goes for `:eval` and `:shadow` runs too, which only the
  scope does not hold.
- The run fragment gains `approval_digest`: hosts generate a migration for the column. A run keeps the digest of the
  approval it started under and stops when the mission has another, so a mission approved again on other terms is for
  another run. **A run under a mission that is at work when you upgrade has none, and stops at its next call.**
- A mission whose `write_scope` holds `"paths"` is refused unless the mission resource names its `path_enforcer`, and one
  with any key but `"actions"` and `"paths"` always is.
- A run resource that names a `mission` must be the one its invocation resource names (`run` in the `invocation`
  section), or it does not compile: its calls would not be held to the mission.
- What a model call used is recorded whatever became of its run. A run cancelled, or taken over by another worker, while
  its call was out was charged nothing for it. `settle` takes `prompt_tokens` and `output_tokens` in place of `tokens` and
  records both, for a run with no `token_budget` too; `record_step` no longer takes either. No migration. A call whose
  worker died is still not counted: nobody learns what it used.
- A worker that renews its lease just before another takes its call over keeps it. The takeover, and the reconciler, now
  match the expired lease they read; before, only a host with a lock of its own on every write was safe.
- A late callback that says what a row's `evidence` already holds adds nothing to it. A provider that sends one again and
  again made the list, and every write of the row, longer each time.
- Of two late callbacks for one row at once, one was lost: the second write replaced the `evidence` the first had added
  to. The second gets `StaleRecord` now, as it always did for a row still open. Only a host with a lock of its own on
  every write was safe.
- `AshAgent.Program` allows only what it is given. `gate/2` is a callback every host has; `:tools` and the budgets
  (`:max_tool_calls`, `:max_asks` and the new `:max_decisions` and `:max_programs`) default to nothing and must be finite. A saved program is
  read and checked with the one that runs it (`c:AshAgent.Program.Host.program/2`, in place of `run_program/3`), so its
  tools, writes and calls count in the verdict and against the same budget. `run/3` needs the `:invocation_id` it runs
  for, and the journal is keyed by it: the same program asked for again acts again.
- The invocation fragment gains the `renew_lease` action: a host lets its job runner alone run it, like `claim`. While an
  outside call is out its worker renews the lease, so a call slower than its lease (five minutes by default) is no longer
  marked `outcome_unknown`, or called a second time, while it is still running. An outside target needs a timeout of its
  own: one that never returns keeps its row `executing`. No migration.
- A run's turn is counted (`step_count`, `tool_call_count`) in the write that journals it. A worker that died after the
  model answered used to leave a turn the run had made and never counted, which its limits then did not see. No
  migration.
- An invocation resource that names its run resource (`run` in its `invocation` section) must attach
  `AshAgent.Run.Changes.Wake` to its updates, or it does not compile. Without it every run's tool call waited for
  the `:step` sweep before the run moved on.
- The run fragment gains `paused_at`: hosts generate a migration for the column, and say in their policies who may
  `pause` and `resume` a run. A person holds an unfinished run and lets it go on; a paused run claims no step, whatever
  wakes it. Both refuse an automation principal and a call from inside an agent's work.
- The run fragment gains `mission_id`, `criteria_lock`, `envelope`, `prompt_tokens_used`, `output_tokens_used`,
  `self_checked?` and `verdict`, and `blocked_on` takes `:review`: hosts generate a migration for the columns.

- The run fragment gains `claims_since_turn`: hosts generate a migration for the column. It counts the claims a run
  has had since it last recorded a turn of the model, for `AshAgent.Run.Reading`.

- A refusal's `error_code` is always one fixed code, and its sentence is content. A refused delegation is
  `"delegation_refused"` and a request whose arguments do not fit is `"invalid_arguments"`; both codes used to go on
  with the reason, up to 256 characters. The reason is in `rejection_details`, which is marked `sensitive?` like `args`
  and sealed by a host that encrypts content at rest. The `fail` action accepts it for that, and
  `AshAgent.BusinessError` gains `reason`, which any target may give: an agent run whose call was refused reads the code
  and each message as the call's result. A host that matched on the text after the code reads `rejection_details`
  instead. `AshAgent.Invocation.Target.messages/1` is gone. No migration.

- Approval postures (`AshAgent.Approval.Posture`): which person decides an approval is now the package's rule,
  so small organizations, and organizations being set up, do not need a second person for every act. Hosts name
  an `AshAgent.Approval.Authority` implementation as `authority` in the `invocation` section (required, checked
  at compile time): the posture in force, the holders of the host's roles, its administrator role, and its
  platform operators. Every approved row records `approval_basis` (`:confirm`, `:four_eyes`, `:small_team`,
  `:implementation`), a new attribute on the invocation fragment: hosts generate a migration for the column.
- `approval_basis` is an `AshAgent.Approval.Basis`. It loads the retired `:sole_administrator` as a labelled legacy value and any other word it does not know as `:unknown`, where one such row failed every read it was in, or loaded only if the atom happened to exist. Action inputs, changes and expressions, in an atomic update or set on a create (`Ash.Changeset.atomic_set/3`), refuse both. Ash does not ask a type about an expression wrapped in `{:atomic, expression}`, so that write stores any word. An approved row that waits to run on one becomes `stale` at its claim with the new `error_code` `"approval_basis_retired"`. The column stays text: no migration. A host with a list of labels for `error_code`, or of API types, adds the new ones. A stored word is compared exactly, so `Four_Eyes` loads as `:unknown`. After a basis value is added, an older build treats approvals recorded with it as stale.
- The effects declaration takes `posture_floor?` (accepted only with `approval: :four_eyes`): the effect keeps
  `:standard` behaviour under every posture, and the option is part of the row's effects snapshot, so an
  approval binds it. The snapshot names it only when it is set, so the target digest of every declaration
  without a floor is unchanged, and approvals in flight when a host upgrades still bind.
- `AshAgent.Invocation.Approval.stale_reason/2` re-asks the posture, wherever it is asked: a self-approval the
  posture in force no longer allows (raised to `:standard`, or an `:implementation` that ended) makes the row
  `stale` with `error_code: "approved_by_requester"`, at the decision and again at every claim.
- `AshAgent.Approval.PostureFragment`, for the host's tenant resource: the posture and its end date, and
  `set_approval_posture`, whose validation answers who may change them (one administrator raises; the sole
  administrator, an operator, or an approved four-eyes change lowers; an `:implementation` needs an end date
  within 120 days). The fragment declares no primary key. The four-eyes path needs the host's invocation
  resource named as `invocation` in the fragment's `approval_posture` section; the validation verifies the
  invocation as `AshAgent.Validations.Governed` does, now public as `Governed.verify/3`. A refusal is
  `AshAgent.Approval.PostureChangeRefused`, which a request through `invoke` does not meet at request time.

- `AshAgent.Runtime.prepare_messages/2`, an optional callback, answers what the model sees before each model
  call of a step: `{:ok, messages}` to call with those, or `{:fail, class, code, reason}` to fail the run before
  the call (the class is a failure class, anything else counts as `:permanent`; the code becomes `error_code`).
  Nothing it returns is recorded on the run. A callback that raises, or answers with anything else, fails the run
  before the call (`prepare_messages_raised`, `prepare_messages_invalid`): the model is never called with the guards
  skipped. A runtime without the callback is unchanged.
- `AshAgent.Loop.prepare_messages/2` is a ready answer for it: it folds a long conversation
  (`AshAgent.Loop.Fold`, given a `:context_window`), reads it for loops and stalls
  (`AshAgent.Loop.Guards`: an identical call repeated since the last successful edit, reads without an edit, a
  failing test run again with no edit between, print debugging, a tool call written as text, edits not yet
  checked), steers with one trailing note, and fails a run that cannot make progress with `loop_repeat`,
  `no_progress_reading` or `rerun_failing`. `AshAgent.Loop.Handles` is the reading half of result handles
  (`peek/2`, `grep/2` over a stored result). Emits `[:ash_agent, :loop, :guard]` and
  `[:ash_agent, :run, :fail_fast]`.


### Additions:

- A tool's result is checked before a run's model reads it, as its target's effects declaration says:
  `result_checks` (deterministic `AshAgent.ResultCheck`s) and `verify_with` (a verifier question, with
  `on_low: :record | :flag | :reject`). A check that refuses, raises or gives no ruling withholds the result, and the
  model reads that it was withheld, by which check and why; a judge that fails is `insufficient` and never passes. It
  applies to in-loop reads and governed calls alike (`AshAgent.Run.ToolResult`). The checked result is what the run
  journals, so a replayed conversation reads it and does not check it again, and a read run again after its worker died
  is checked like the first. Both options are part of the target's digest when declared; a declaration without them
  hashes as before. `AshAgent.VerifyWith.Recorder.record/2` may now receive the run's tool context in place of an
  action input. No migration.
- A person's review of one criterion of a mission: `AshAgent.Mission.CriterionReview`, a fragment for the record, and
  `AshAgent.Mission.Review`, its rules as pure functions. A criterion is accepted, or waived with a written reason. Accept
  only a `met` criterion or one that waits for a person (`review`), which then counts as met; waive only one that is not
  known (`unknown`, or `stale`), which then counts as waived and never as met. A `not_met` criterion can be neither.
  Only a person reviews, never the person who approved the mission, and once per criterion. A review binds the
  mission's criteria lock, the criterion's version and the judged run, and lapses when any of them changes: a lapsed
  review is out of date and is not counted. The host stamps a review in a change of its own, from its own reading of
  the criterion.
- An optional `label` for an agent (`use AshAgent.Agent, label: "Licence reader"`), carried into its version like the
  other definition fields, so a page can show a person "Licence reader" in place of `clinic.licence_reader` and
  translate it through the host's own catalog. The label is content: a changed label is the next version. A version
  with no label hashes as before, so upgrading writes no new versions. `create_draft` and `revise_draft` accept it. The
  agent version fragment gains `label`: hosts generate a migration for the column.
- Bounded delegation (`AshAgent.Delegation`), opt-in: a second fragment beside `AshAgent.Run` with a governed
  `delegate` action that starts a narrowed child run of another agent. The child's tools, principal, subject, write
  scope and budget (four meters, at most 40% of what is free of each) can only be less than its parent's; asking for
  more is refused. It reports back in a typed envelope, its approvals are its own, and it is cancelled and held with
  its parent. A host that adopts it generates a migration for five columns and declares the effects of `delegate`; a
  host that does not is unchanged. The call is for the version of that agent that is published when it is asked for:
  the version is in what an approver is shown and in what their approval binds, and the call is refused when another
  one is published, or it was withdrawn, before the child starts. See `documentation/adr/0001-bounded-delegation.md`.
- Host run facets: `config :ash_agent, :open_lineage_run_facets` names a provider (a module with
  `run_facets/1`, an `{module, function}` pair, or a one-argument function) whose map is merged under
  `run.facets` on every event — `START`, `COMPLETE` and `FAIL`. The package's `parent` facet wins a
  key clash. A provider that raises, fails or answers with a non-map is logged, and the event goes
  out without host facets. Facets carry structural names only.

### Fixes:

- A run cancelled, or taken over by another worker, after its model's answer was recorded and before what it used was
  settled ends that worker's step as superseded. The step ended in an error on a cancelled run, and went on to record
  the outcome of a run whose lease had passed on. What the call used is charged as before.
- Cancelling a run, or a run failing, while a worker claims or completes one of its tool calls waits for that write
  and then goes through. It could be refused as a stale record, with nothing cancelled, and had to be asked again.
- Recording how a tool call ended takes locks in the same order as every other write, on a host that takes one of its
  own with every write (an audit log written in order). The invocation was locked first, so a run being cancelled at
  that moment and the worker could each hold what the other wanted, and the database ended one of them. A completion
  that meets another write of its row is made again under the same lease; a lost lease is still lost.
- A step whose record met another write of the run (its budget extended while the model was called, on a host that
  locks every write to a row) was dropped as superseded although its lease still held, and its model call was made
  again after the lease ran out. The record is now written on the run as it stands; only a lost lease drops it.
- A tool call whose arguments cannot be read no longer fails the run. A governed call whose `input` was a string
  (or a list, a number, a boolean) became an invocation whose `args` was not a map, so the step's write was refused
  and the whole run failed as `rejected` (`invalid`), with no cause recorded. Such a call is now answered, like a
  call to a tool the step did not offer, with what is wrong (`not run: rejected`, `code: invalid_arguments: ...`,
  one entry in `errors` for each message), and the run goes on; the other calls of the step run as before. A string
  `input` is refused even when it holds JSON, as ash_ai refuses it in the loop. Arguments sent flat, with no `input`
  (`{"path": "x"}`), are read as the action's inputs when every top-level key is one of its inputs or one of the
  tool's own controls; any other key refuses the call and says the inputs go under `input`, where before the call
  was read as having no inputs and refused for missing ones. In-loop reads read their arguments the same way.
  A governed call is requested from the text the model sent, read strictly, never from the loop's reading of it: the
  loop closes what a cut-off text left open, strips code fences and trailing commas, and reads text it cannot repair
  as no arguments, so a call could have been requested with arguments the model never wrote. Such a call is now
  answered too. (An in-loop read still receives the loop's reading of its arguments.) The keys a refusal names are
  few and cut short. `AshAgent.Run.Toolset` gains `normalize/2`, `request_args/2`, `sent/1` and `refusal/1`; `args/2`
  keeps its return.

- A NUL character (`\u0000`) a model writes no longer fails the run: PostgreSQL cannot store it. A governed tool
  call whose arguments hold one (in a value, a nested value or a key) is refused at request time, the row names the
  path, and the model can send the call again. In what is only a record (a journaled message, a tool call's name
  or id, the answer, a tool result, an invocation's result) each NUL is stored as the text `\u0000`, never dropped
  silently (`AshAgent.Storable.mark/1`). A step write the database refuses for any other reason is logged and fails
  the run with its error's class, or `"error: <kind>"` (the exception's module and a database error's SQLSTATE
  condition, never its message).

- `approval_posture` takes `tenant_attribute`: the attribute of the row whose value is the tenant its
  `AshAgent.Approval.Authority` is asked about for a posture change, defaulting to the resource's primary key
  when that is a single attribute (a resource without one names an attribute; the compile-time check refuses a
  name that is not an attribute). `AshAgent.Approval.Validations.PostureChange` now asks the authority about that
  attribute's value on the row being changed, never a tenant the caller passes: a lone administrator may change
  their organization's posture without passing a tenant, and an administrator of another tenant who passes their
  own is no longer answered as this row's administrator.
- `AshAgent.Approval.PostureFragment`'s documentation no longer tells a host to attach
  `AshAgent.Validations.Governed` to `set_approval_posture` for the four-eyes path. The path is the fragment's
  own: name the invocation resource as `invocation` in the `approval_posture` section and declare the action
  four eyes with `posture_floor?: true`; the validation verifies the invocation itself, and attaching `Governed`
  would refuse the sole administrator's and an operator's direct changes.

- A model turn with no text and no tool call is no longer read as an answer that does not cast. A request to
  "answer again with only the answer" tells a model that was still calling tools to stop, and a provider that
  drops the call it was making returns exactly such a turn (with a finish reason of `tool_calls`; ash_ai's
  `AshAi.ToolLoop.Result` does not carry the finish reason, so a run cannot tell this from an empty `stop`). The
  call is now made again on the same repair budget (`max_repairs`), unchanged until the last retry, which adds a
  note saying the turn had no tool call and no text. Past the budget the run fails as `:rejected` with
  `error_code: "empty_turn"` instead of `"output_uncastable"`. Each empty turn emits
  `[:ash_agent, :run, :empty_turn]` with the run's id, what became of it (`:retry`, `:nudge`, `:failed`) and its
  repair count, and its tokens are counted like any call's. An empty turn can never complete a run, so no run
  that completed before is affected; a text answer that does not cast is repaired as before.

### Features:

- OpenLineage run events (`AshAgent.OpenLineage`): a host that configures an emitter
  (`config :ash_agent, :open_lineage, ...`, as a module with `emit/1`, an MFA or a one-argument
  function) is handed an OpenLineage `START` when a run is created, `COMPLETE` when it completes and
  `FAIL` when it fails or is cancelled. A delegated child's `START` carries the parent run facet, from
  the invocation the run was started by, and a final event names the run's recorded invocations as
  input/output datasets by their structural target names. Nothing of the run's content is ever in an
  event: no input or answer, instructions, tool arguments or results, principal, tenant or subject.
  With no emitter configured nothing is emitted and nothing fails; an emitter that raises is logged
  and does not change the run's write.
- A request may say why it is made: `invoke` takes an optional `reason` and `request` accepts one, recorded on the
  invocation's new `reason` attribute for whoever approves it (hosts generate a migration for the column). It is
  free text, trimmed, blank read as none, and bounded at `AshAgent.Invocation.reason_max_length/0` (1,000)
  characters: a longer one is refused on `reason` (`Ash.Error.Action.InvalidArgument` through `invoke`,
  `InvalidAttribute` through `request`) and nothing is recorded. It is not part of a request's identity: no digest
  covers it, an approval does not bind it, and a repeat request with the same key and other wording returns the
  existing row with the reason it was first given. Additive and optional: a request without one is unchanged.

- The verdict event: `[:ash_agent, :mission, :verdict]` (`AshAgent.Mission.Verdict.event/0`) is emitted after a
  run under a mission is moved on its verdict, by its done-condition or by a person's `decide`, with the run's id, its
  mission's id, the verdict, the status it moved to and the source (identifiers and the verdict only, nothing of
  the run's content). A host can route on the verdict, not just the status.

- Missions (`AshAgent.Mission`): the goal-bound unit of agent work. A mission binds a goal held as acceptance
  criteria and their lock, an envelope of four meters (prompt tokens, output tokens, tool calls, a deadline), a
  write scope, an agent version and a subject; a person approves it over a digest of the goal, the lock and the
  envelope (`AshAgent.Mission.Approval`), and a revision of any of them needs approving again. `start` with
  `mission_id` binds a run to it.
- A done-condition (`AshAgent.Mission.DoneCondition`) decides when a run under a mission is done: deterministic
  observations, then the journeys the change touches, then judged criteria. `met` completes the run, `not_met`
  gives a repair turn naming the failed criteria within `max_repairs`, anything else waits on a person (`decide`).
  The verdict, in the acceptance verdict vocabulary, is recorded on the run; unknown never passes. A host may give
  one self-check turn before it runs. Observed criteria use `AshAcceptance.AgentRun.Criterion` when it is loaded;
  the package does not depend on it.
  The done-condition runs under a lease of its own (`lease_for/2`, default 300 000 ms), renewed through
  `record_step` (`lease_for` with outcome `:running`) under the same epoch, so a slow check is not taken over by
  `recover`.
  The run's evidence is gathered once per check and shared: a judge gets it, with the final answer, in its
  `opts` (`evidence`, `output`), so judging never re-runs the host's checks.
  A run is judged only against the goal approved when it started: when the mission's approval no longer holds, or
  its criteria lock is not the run's, the run waits on a person instead. The done-condition sees the run with the
  model call that gave the answer counted.
- A spent meter of a mission's envelope makes the run wait on `:limit` until `extend_envelope`.
- Extract, then verify (`AshAgent.Preparations.VerifyWith`): a declared verifier question on a generic action,
  typically a prompt-backed one, judged over the result after the action succeeds and recorded with it. The verdict
  vocabulary is `met | not_met | review | insufficient`; only `met` passes, and a judge that fails or answers outside
  the vocabulary is `insufficient`. `on_low` is `:record` (advisory, default), `:flag` (the entry under
  `:verification` on a map result) or `{:route, action}` (a declared review action); the action is never failed.
  The judge is a behaviour (`AshAgent.VerifyWith.Judge`); the default judges through `ash_acceptance`'s judged
  criteria when that package is loaded (it is not a dependency). The host records the entry
  (`AshAgent.VerifyWith.Recorder`); it carries the calling run's lineage. Telemetry:
  `[:ash_agent, :verify_with, :verdict]`.
- `AshAgent.Lineage.from_context/1`: the run, step, tool call and invocation an action was called from, read from
  `context.ash_agent` (an invocation's stored run, step and tool call, or a direct governed read's run id; never a
  run read out of the invocation's key, which a requester chooses). `AshAgent.Invocation.Executor.context/1` now
  carries `run_id`, `step_seq` and `tool_call_id` from the row. A host stamps it on whatever it records on an agent's behalf, so the record traces back to the run.
  `parse_invocation_key/1` is the inverse of `AshAgent.Run.Stepper.invocation_key/3`.
- `AshAgent.AgentVersion.Changes.RetireSuperseded`: a change a host adds to `apply_publish` when its latest published
  version is the live one, so publishing retires the key's earlier published versions in the same transaction. Runs
  pinned to a retired version carry on. Not for a host where a separate release step chooses the live version.
- `request` accepts `rejection_details`, so a host can encrypt it with `ash_cloak` like `args` and `result`:
  `ash_cloak` turns an accepted attribute into an argument, and the request change writes its refusal to
  whichever the resource has. A caller's value is discarded; only the request's own refusal writes it.

- Request-time pre-check. A live request that fits its target's inputs is then checked against the action itself, as
  the principal it will execute as, through the new optional `c:AshAgent.ExecutionIdentity.precheck_actor/1` (the
  actor built from the request's row as it will be written, tenant and lineage included, before it is stored; a host
  usually answers with `actor_for/1`, and one that does not implement it keeps today's behaviour).
  `AshAgent.Invocation.Target.precheck/3` builds the real input — `for_create`, `for_update`, `for_destroy` or
  `Ash.ActionInput.for_action` — running the action's changes and validations, a state machine's transition check
  included, but no before or after hooks, and then asks `Ash.can?` of exactly that change. A failure rejects the row
  before anyone is asked to approve it: `error_code` `invalid_request` (a validation, change or transition) or
  `not_permitted` (a refusal, whose message is always "not permitted", never why or whether a record exists), and the
  per-field errors (`path`, `message`, `did_you_mean` for an unknown input, whose candidates are the closest names in
  the action's input contract) as the new `rejection_details` attribute, marked `sensitive?` like `args`. A run's
  next model turn reads them: the tool result of a request-time rejection is
  `{"error": "not run: rejected", "code": ..., "errors": [...]}`. Runs that are not live are not prechecked, and
  execution checks everything it did before. Hosts generate a migration for the column. Breaking:
  `AshAgent.Invocation.Target.prepare/3` returns `{:error, errors}` as a list of error maps (`message`, and `path` and
  `did_you_mean` when known) instead of strings; `AshAgent.Invocation.Target.messages/1` joins them as before.
- A request for more information. An approver may answer an invocation awaiting approval with `request_info` instead
  of a decision: `apply_decision` with `outcome: :request_info` parks the row in the new `request_info` status, which is
  never claimed and to which no decision applies, and `provide_info` returns it to `awaiting_approval` once the
  requester has answered, with a new approval window and the same binding. `AshAgent.Execution.Status` reads it as
  `:waiting` on `:requester`, a run waiting on such a tool call keeps waiting, and cancelling the run cancels it.
  `AshAgent.Invocation.open_statuses/0` is the one list of statuses that have not ended.
- Spans. A claimed step emits `[:ash_agent, :run, :step]` and a claimed invocation's execution
  `[:ash_agent, :invocation, :execute]`, as `:telemetry.span/3` events whose metadata is the row (and the step's agent
  version), with the result on `:stop`. `AshAgent.OpenTelemetry` names the span each is reported as under the
  OpenTelemetry GenAI semantic conventions, pinned at v1.41.0: `invoke_agent {agent key}` with the version's
  `content_hash` as `gen_ai.agent.version`, and `execute_tool {target}`. It builds no content attribute, and its
  `status/2` reads only the outcomes that finished the work as ok. The package still depends on no OpenTelemetry
  library; the host's handler starts the spans.
- Execution history. `AshAgent.Execution.Source` is a behaviour a host implements once for each kind of record a
  reader follows an execution through: `read/2` reads the rows of a trace (its correlation id and the references
  already in it) as the viewer, at most a limit at a time with a cursor, and `to_entries/1` maps them to entries of
  one shape (`at`, `kind`, `status`, `blocked_on`, `source_ref`, `parent_ref`, `definition_ref`, `actor_label`,
  `cost`, `recorded?`, `summary`), built with `Source.entry/1`. `AshAgent.Execution.Status` holds the six statuses
  entries share (`waiting`, `running`, `succeeded`, `failed`, `cancelled`, `uncertain`) and places every invocation and
  run status in them; a status it does not know, or none, is `uncertain`.
- The release decides which version of an agent runs live. `AshAgent.ReleaseManifest` takes an optional `agent_version/2`
  (the id of the version the active release pins for an agent key, or nil). A live run's `start` pins it instead of the
  latest published version, so publishing a candidate does not make it live; with no release pinning the agent, or a
  host that does not implement the callback, the latest published version runs as before. Runs that are not live are
  unchanged.
- Releases. The `invocation` section takes an optional `release_manifest`, a module implementing the new
  `AshAgent.ReleaseManifest` (`active/2`: the release live in a tenant that covers a target, with its id and digest). `request` records the
  active release as `release_manifest_id`, an approval binds its digest as `manifest_digest` in its
  `authorization_details`, and `apply_decision` and every `claim` find the row `stale` with `error_code`
  `"manifest_changed"` once a different release is active. A host that declares none binds nothing.
- Taint. `AshAgent.Run` gains `tainted?` (default `false`): set once a call that reaches outside the application
  (`open_world?`, or an effects snapshot that says nothing) has succeeded and answered the run, and never cleared. It
  is recorded, not enforced, so a host can report or admit on it. `record_step` takes a `tainted` argument for it.
  Hosts generate a migration for the column.
- Runs that cause no effects. `AshAgent.Run` gains `mode` (`:live`, `:shadow`, `:eval`; default `:live`) and
  `fixtures` (`%{"Resource.Module.action" => result}`), both accepted by `start`, and `run_principal/3` is given the
  mode as `:mode` in its context. The `invocation` section takes an optional `run` (the host's run resource): a run's
  tool call then takes the run's mode, read from the run row. A row that is not live is routed `ready` even when its
  declaration asks for an approval (`approval_mode` still records it), is never claimed unless its target is a read
  that stays inside (`AshAgent.Invocation.Changes.Claim.runs?/1`), and is answered by the new machinery action
  `simulate` from the run's fixture: `succeeded` with `simulated: true` (new attribute) and the fixture as `result`,
  or `failed` (`:permanent`, `"no_fixture"`). Hosts generate a migration for the three columns.
- `record_step` enqueues the next `:step` job only when it leaves the run queued. A run it leaves waiting is woken by
  what it waits on (`AshAgent.Run.Changes.Wake`, `extend`) or found by the sweep; with `:executing` out of the unique
  states, enqueueing it too left a job that could only end as `:skipped`.
- usage-rules/triggers.md: the `:step` trigger is unique while a job waits, not while one runs
  (`worker_opts unique: [period: :infinity, states: [:available, :scheduled, :retryable]]`). With ash_oban's default
  the executing job counts, so a step that took its tools in its loop and left the run queued had its next job
  dropped, and the run waited for the sweep.
- A run's token budget is held before each model call and settled after it. New `AshAgent.Run` attributes
  `budget_reserved`, `budget_holds` (each unsettled hold, keyed `"<run id>:<lease epoch>"`) and `budget_lock`, and
  actions `reserve` and `settle` (both under `optimistic_lock(:budget_lock)`; `reserve` also filtered on the sum
  staying within `budget_limit`, and refused with `AshAgent.Run.BudgetExhausted` when it would not) and `extend`
  (raises `budget_limit`; a run waiting on its budget is queued again). The step reserves what is left before its call
  and settles the tokens the call used, however the call ended; a refused reservation makes the run wait on its
  budget, with no call. A hold whose worker died is released by the run's next lease. `AshAgent.Run.Budget` holds
  the retry loop. `record_step` no longer takes `tokens`: `settle` alone writes `budget_spent`.
- A run can name the record it is about: `AshAgent.Run`'s `start` accepts `subject_type` (a resource's module name)
  and `subject_id`, both or neither. The starter must be able to read the record (one they cannot is refused like one
  that does not exist), and it is left in the changeset context as `ash_agent.subject` for the host's changes on
  `start`, as an invocation's `request` leaves its subject, so a host can seal the run's content under the subject's
  erasure key.
- `complete_external` accepts `result`: what handed-on work came back with (a person's answer, a callback's payload),
  recorded on a row that succeeds and read by a run's next step as the tool call's result. A failed outcome and a late
  callback on a final row record none.
- A run offers a toolset target its domain (or its resource) exposes as an ash_ai `tool` under that tool's name,
  description, `action_parameters`, `load` and `select`, so a read can hide ash_ai's filter and sort controls from a
  model. An in-loop read run again on resume has the run in its action context, as it has in the loop.
- Durable agent runs: `AshAgent.Run`, a fragment for a run of a pinned agent version, and `AshAgent.Step`, its
  append-only journal (one row per message). One `:step` job is one model call: `claim_step` takes the lease under
  `optimistic_lock(:lease_epoch)` (and checks the deadline, drift, the step and tool-call limits and the token
  budget), the model is called through ash_ai's tool loop with no transaction open, and each message the loop emits is
  recorded under the fence (`record_step`, filtered on the epoch and the journal's `step_seq`). Only Ash `:read`
  actions that do not reach outside run in the loop; every other tool call becomes an invocation keyed
  `run:<run id>:<step seq>:<tool call id>`, and a step repeated after a worker died reads its recorded result. An
  answer is cast to the version's `output_type`, with up to `max_repairs` repair turns, then `failed(:rejected)`.
  `request_cancel` cancels a run and its unstarted invocations. `needs_step` is a derived calculation over the host's
  invocation resource; `AshAgent.Run.Changes.Wake` wakes a run when one of its invocations finishes. New host
  behaviour `AshAgent.Runtime` (the model and transport a step uses) and optional `AshAgent.ExecutionIdentity`
  callbacks `run_principal/3` (who may start which agent, and as whom it runs) and `requester_for/1` (who requests a
  run's tool calls). `req_llm` is now a dependency.
- `AshAgent.AgentVersion.Definition.publish_problems/1` also refuses an `output_type` that names no Ash type, and two
  toolset targets that would be offered under the same tool name.
- `AshAgent.AgentVersion`, a fragment for immutable, numbered agent versions that a run pins (`draft → published →
  retired`), and `AshAgent.Agent`, the declaration of an agent in code. `register_from_code` syncs a declaration and
  writes a new draft only when its content hash changed; a changed tool changes the hash. `apply_publish` refuses a
  toolset target without an effects declaration, one that changed since the draft was written, or a missing limit, and
  records who runs act as (the requester by default, or a named automation principal; `requesterless` only with one).
  `AshAgent.AgentVersion.Definition.check_pinned/1` fails a pinned version whose tools drifted with
  `AshAgent.AgentVersion.DefinitionDrift` (`:definition_drift`).
- An attempt that may have reached outside is never ended as though nothing ran. A row an earlier attempt of which
  may have reached an outside target becomes `outcome_unknown`, for reconciliation, where it would have gone `stale`
  at claim (including through a host's change calling `AshAgent.Invocation.Changes.Claim.stale/2`), been cancelled
  from `ready`, or failed before its target ran (no authority, a target that no longer resolves, a subject out of
  reach). An outside target that had started and returns an error the host did not classify, or raises, is
  `:indeterminate`, not `:rejected` or `:permanent` (`AshAgent.Invocation.Failure.classify_started/1`); a forbidden
  error stays `:denied`. An idempotent outside target out of attempts is `outcome_unknown`, not failed. An expired
  lease is taken over at claim, or re-readied by `requeue`, only while `attempt_count` is below `max_attempts`;
  past that, `reconcile` makes it `outcome_unknown` (outside) or fails it as `:transient`, `"attempts_exhausted"`
  (internal).
- The executor checks an approved row's subject once more on the record its target is about to write, inside the
  target's transaction for an internal one: a `version_number` other than the one approved makes the row `stale`
  through the new `mark_stale` action, and nothing runs. `AshAgent.Invocation.Target.run/3` takes `:preconditions`
  and returns `{:not_run, reason}` for anything refused before the action started.
- `AshAgent.Validations.Governed` requires the claim's secret. `AshAgent.Invocation.Executor.claim/3` makes one for
  each claim, stores only its digest (`lease_token_digest`, a new attribute; `claim` takes it as an argument) and
  hands it to the target in `context.ash_agent.lease_token`; a caller without it is refused with reason
  `:not_executor`. The requester knows the row's id, key, epoch and arguments, so they could otherwise run a governed
  action themselves while the row is executing.

- `AshAgent.Validations.Governed`: a validation that refuses a governed action unless its own invocation is running
  it. It reads the invocation named in `context.ash_agent` and requires it `executing` under the named lease epoch,
  for this action, with an `args_digest` matching the inputs given (plus the acted-on record's primary key), and the
  actor to be the invocation's principal. It has `atomic/3` and is temporal safe; a refusal is
  `AshAgent.Invocation.Ungoverned` with a `reason`. `AshAgent.ExecutionIdentity` gains a required callback,
  `principal_of/1`, the inverse of `actor_for/1`, which the validation calls.

- Approvals bind the request they approve. `request` records, for a row awaiting approval, its RFC 9396
  `authorization_details`, their `approval_digest` (SHA-256 of the RFC 8785 canonical JSON) and `approval_expires_at`
  from the declaration's `approval_expires_in` (`AshAgent.Invocation.Approval`). `apply_decision` makes an approved row
  ready only while the digest recomputed from the row, the target as declared now and the preconditions' records as
  they stand now still matches and the approval has not expired; `claim` checks the same before every attempt.
  Otherwise the row is `stale`, with `error_code` naming why. `AshAgent.Invocation.Target.current_preconditions/2`
  reads the preconditions' records as they stand now.
- Execution paths, typed failure and reconciliation for `AshAgent.Invocation`. A transient failure makes a row ready
  again after a backoff, up to the `invocation` section's `max_attempts`, then fails it as `:transient`; `retry` makes
  it ready again. An outside target that is not idempotent is never called twice for one claim: an error that leaves
  its effect in doubt, or a lease that expires with no outcome, makes the row `outcome_unknown`. The new `reconcile`
  action (the host's required `:reconcile` trigger) re-readies an expired lease when a rerun cannot repeat the effect,
  settles an unknown outcome through the target's `reconcile_with` lookup, and otherwise asks a person
  (`request_resolution`, `apply_resolution` with `:succeeded`, `:failed` or `:retry`). A target can hand its work on by
  returning an `AshAgent.Invocation.Dispatch`: the row is `dispatched`, holds no lease, and is settled by
  `complete_external` or by its deadline. A late callback on a final row is kept in `evidence` and changes nothing
  else. New actions: `defer`, `dispatch`, `mark_outcome_unknown`, `requeue`, `complete_external`, `request_resolution`,
  `apply_resolution`, `retry`, `reconcile`.
- `AshAgent.BusinessError{code}` and the `AshAgent.FailureClass` protocol, with which a host classifies its own error
  types. `AshAgent.Invocation.Failure` holds the table: class, what happens next, and what a process sees
  (`bpmn/1`: a business error code, an incident, or waiting).

- `AshAgent.Invocation`, a fragment for the invocation record: attributes, the lifecycle as a state machine, and the
  actions `invoke` (get by key or request; the same key with a different request is an
  `AshAgent.Invocation.IdempotencyConflict`, never an upsert), `request` (resolves the target, checks its arguments
  without running it, snapshots its effects declaration, digests target and arguments, routes to `ready`,
  `awaiting_approval` or `rejected`, and enqueues `:execute` for a ready row in the same transaction), `claim` (next
  lease epoch under `optimistic_lock`), `succeed` and `fail` (filtered on the claimed epoch), `apply_decision`,
  `request_cancel` and `execute` (a generic action with no transaction; `AshAgent.Invocation.Executor`).
- `AshAgent.ExecutionIdentity` and `AshAgent.DigestKey`, the behaviours the fragment calls, named in the resource's
  `invocation` section and checked when it compiles.
- Automation principals carry the person they act for (`on_behalf_of`) and their `agent`, both part of the principal's
  identity, so `invoke` never returns one person's row to another under the same automation.
  `AshAgent.ExecutionIdentity.delegation/1` states a principal as RFC 8693's `act` claim, and `request` stores it in
  `delegation`. A host's `actor_for/1` refusal reason, when an atom, is recorded as `"no_authority: <reason>"`.
- An update or destroy target whose record the executing actor can no longer read fails as `:denied`
  (`AshAgent.Invocation.SubjectUnreachable`, forbidden), and one whose record is gone as `:rejected`; both were
  recorded as `:permanent`.
- `AshAgent.Digest`: RFC 8785 canonical JSON, SHA-256 and HMAC-SHA256 digests of it.
- `AshAgent.Effects`, a resource extension declaring per action what it does to the world: MCP's four tool-annotation
  hints with MCP's defaults, an explicit ACP tool kind, approval (`:none`, `:confirm`, `:four_eyes`) with approver role
  and expiry, intent, a reconciliation action and preconditions. Verifiers reject `read_only?: true` on anything but an
  Ash `:read` action, declarations for missing actions, four-eyes approval without a role, and reconciliation or
  precondition names that do not exist. `AshAgent.Effects.Info` reads declarations.
- `AshAgent.Effects.Domain`, a domain extension that checks every action the domain exposes as an ash_ai tool is
  declared: an error when the resource uses `AshAgent.Effects`, a warning otherwise.
- The repository: a mix project for the `:ash_agent` application with `AshAgent` as its root module, depending on
  `ash`, `spark`, `ash_ai`, `ash_state_machine` and `ash_oban`. No fragment, extension or behaviour is built yet.
- A test host: plain `Ash.Resource` modules on Postgres in `test/support`, standing in for an application that
  consumes the package.
- The boundary check, `scripts/check-boundary.sh`, and its self-test. CI fails on a reference to a `Phoenix*`,
  `AshEnterprise*` or `AshBpmn*` module and on a Phoenix package reaching the dependency tree by any path other than
  `ash_ai -> ash_json_api -> phoenix`.
- Added `code_revision`, `policy_version` and `evaluator_suite` to the mission fragment, and the `AshAgent.Mission.Pins` behaviour a host names as `pins` in its `mission` section. `approve` records what the host answers and the approval binds it (`AshAgent.Mission.Approval.shown_digest/1` is the digest to show a person); a mission whose host now answers other pins no longer holds. A host with no `pins` keeps its digests and records `nil`. A host that already installed the fragment regenerates its migration.
- Added `changes_access?` and `migration?` to the effects declaration. A mission whose write scope names an action declared `changes_access?: true` is refused when it is defined or approved, and a call to one under a mission is outside its scope whatever the scope says. An action declared `migration?: true` must declare an approval other than `:none` (the verifier refuses it otherwise), so a person is asked for each call. `AshAgent.Effects.Info.changes_access?/2` and `migration?/2`, `AshAgent.Invocation.Target.changes_access?/1` and `migration?/1`, and `AshAgent.Mission.Scope.migrations/1` read them. A declaration without them keeps its digest.

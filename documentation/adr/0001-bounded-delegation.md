<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# ADR 0001: A run may start a narrowed child run

**Status:** accepted, 2026-12-13. Built as `AshAgent.Delegation`. Amended the same day, before any host adopted it: the
call is bound to the version that is published when it is asked for (section 1).

## Context

An agent run sometimes has a part that stands alone: reading a set of records, say, while the run keeps its own
conversation short. One agent starting another is also how authority, spending and responsibility get lost. A host
needs the first without the second: a child that can do less than its parent, spends from its parent's budget, and
whose answer is evidence and not an order.

The invocation already gives a tool call a key, an approval, a fence and a state that waits for work done elsewhere
(`dispatched`). A run already has a budget held on its row before it is spent. Delegation is built from those two.

## Decision

**`AshAgent.Delegation` is a second fragment, beside `AshAgent.Run`, that a host adds to its run resource.** It brings
the `delegate` action, a parent reference, and what a run records about its children. A resource without it has no new
column, action, callback or behaviour.

### 1. The child can do less, never more

`delegate` starts a run of another agent's published version, through `start`, as the person the parent runs for. The
host's policies and start grants rule on it as on any start. Then, in the child's own create:

| | The child gets | Refused |
|---|---|---|
| Tools | Those the call names | One the parent does not have now, or that the child's pinned version does not hold under the same digest |
| Principal | The parent's, or an automation acting for the same person | Anyone else, including the person when the parent is their automation |
| Data | The parent's tenant and subject | Nothing can be asked for |
| Writes under a mission | Targets in the mission's `write_scope["actions"]` | Any other write. A scope that names no actions allows none, and one whose approval no longer holds allows no child |
| Budget | See below | More than may be given |

What narrowed the child is recorded in its `delegation`, and every step offers only those tools. More than is allowed
is **refused and said**, not cut down: a model that asked for a tool and silently got a child without it would believe
work was done that was not. The refused call's `error_code` is always `"delegation_refused"`. What was asked for and why
it cannot be had is in the call's `rejection_details`, sealed like its arguments by a host that encrypts content, and
the model reads it as the call's result.

A parent whose own version has drifted (a tool changed since it was published) gives nothing away: it would end for it
at its next claim.

`delegate` runs only as the invocation that the parent's own step requested. It checks the invocation's key, the
principal, and the call and its arguments in the parent's journal, because anyone who may request an invocation can
write a run's id in it, and a call the step answered itself leaves its key free.

**The version that was approved is the version that runs.** The call names an agent. The version a live run of that agent
would start on is looked up when the call is requested, and kept on the invocation as a precondition
(`AshAgent.Delegation.Binding`): its id, the agent's key and the version's number. It is therefore in the
`authorization_details` an approver is shown, under the `approval_digest` their approval binds, and on a call that needs
no approval too. No input of any action sets it.

The child starts on that version or not at all. When it starts, the current version is looked up again. The call fails
with a reason the model reads when the published version is another one, and when the one it names was withdrawn, even
where a release still names it. The model may ask again, which is a new call, for the version that is published then, and
with a decision of its own. A call for an agent with no published version is refused as it is requested, before anyone
is asked to approve it. Starting the newer version instead would run instructions nobody approved, and starting the
older one would run what someone has since replaced or withdrawn.

### 2. One level, or two when the first only coordinates

A child may delegate again only when its version is still published and holds nothing but `delegate` and in-loop
reads, and then only to a child whose tools are all in-loop reads. There is no third level. `delegate` itself cannot
be given to any other child.

Children that only read may work side by side. A child that holds any other tool is refused while another such child
of the same run is at work, or has ended and left a call that is still being made or whose outcome is not known.

### 3. Budget: a share, held before it is given

Four meters: prompt tokens, output tokens, tool calls, seconds.

* **The share.** Of one meter, *unspent* is the limit less what was spent, and *free* is that less what is held for
  children at work. A child gets at most 40% of what is free, rounded down, and never so much that less than 40% of
  what is unspent, rounded up, stays free. Both roundings favour the parent, so with fewer than three units free
  nothing can be given, and the delegation is refused. Of 100 units a first child gets at most 40, a second beside it
  20, a third nothing until one ends.
* **Time** is not used up by being shared. A child's deadline is at most 40% of the time its parent has left.
* **A limit is required.** A run with no limit on a meter has nothing to carve from, and cannot delegate. The token
  budget bounds both token meters and the two together; a mission's envelope bounds each by itself. Two amounts
  that fit one at a time and not together are refused.
* **Where it is held.** On the row of the run that delegates, under its `budget_lock`. A parent of depth 1 was itself
  carved from the root, so carving from the immediate parent bounds the tree, and one row is written, not two.
* **Atomic.** The hold, the child and the invocation's `dispatched` state are one transaction. Two delegations
  decided on one reading cannot both be written: the second matches no row, is taken back whole, and is decided again
  from the row as it now stands.

What happens to a grant:

| The child | The parent is charged | Returned |
|---|---|---|
| Completes, fails, or is cancelled | What it used | The rest, in the same transaction |
| Ends while its own model call is open (it was cancelled) | At least its whole grant: what that call used is not known | Nothing |
| Ends while its own children are at work (they end with it) | What it used, and all they held | The rest |
| Crashes | Nothing yet: it is recovered and goes on under the same grant | |
| Is replayed | Nothing: no second child, no second hold | |
| Never reports | It ends at its deadline, and is charged as above | The rest |
| Uses more than its grant | What it used | Nothing |

What a dead worker left is read in the parent's disfavour when a grant is carved and in the child's when it is charged:
calls in the journal that were never counted are counted, and tokens no step recorded count against both token meters.
A hold of the parent's own that a dead worker left is released, as the parent's next step would release it.

**The last row is a limit, not a feature.** A provider says what a call used after it. A run's step holds what is left
of its budget and then makes one call, so the last call of any run can pass its budget, and that was so before. A
child's is charged to its parent in full, and stops the parent at its next claim when it passes the parent's limit
too. Tool calls have no such slack: the call after the last is refused before it runs, and a refused call is not
charged. Two uses are not charged, the first as before: a model call whose worker died before it was settled, and what
the open call of a cancelled child used past the child's grant, since it is known only after the child was settled.

A child that runs out ends. A run without a parent waits for its host to lift the limit; a child's budget is its
parent's, `extend` refuses it, and waiting would hold the parent up. It reads as `exhausted`, and the parent, or a
person, decides. A child that has used up its tool calls may still answer.

### 4. What comes back

A child's answer is a report, whatever its version's `output_type`: after its first answer it gets one turn that asks
it to check its work and report, listing the handles it may cite. The report is strict JSON: a summary, claims that
each cite at least one of the child's own tool results, artifacts, and the checks it ran. An unknown key, or a handle
it does not have, is a report that does not read, and is repaired on the version's `max_repairs`.

The parent reads an envelope: `status`, the run and agent, the budget granted and used, and the report or the reason
there is none.

| `status` | When |
|---|---|
| `succeeded` | It completed, and its report read |
| `unreadable` | It answered, and the answer never read as a report; or the stored report cannot be read any more |
| `exhausted` | Out of tokens, steps or time |
| `cancelled` | Someone cancelled it |
| `failed` | Anything else, also a child that never reported, or a state this package does not know |

The report is read from the child's own row, which only its own step writes, and only of a child that completed. The
result on the invocation is not what is believed: whoever may call `complete_external` can write it. Nothing but a success carries any
of the child's text: the reasons are the package's. The report reaches the model as a tool result marked as data, and
a child that took in outside content taints its parent, as the parent's own call would have.

### 5. Approvals do not travel

Approving the `delegate` call approves starting the child, and nothing the child does. Each call of the child that
needs an approval is an invocation of its own, with its own decision. A parent's approval is never read for a
child's call, nor the reverse, and a report approves nothing.

### 6. Cancelling, and pausing

A run that ends, however it ends, cancels its unfinished children and theirs in the same transaction. The rule that
makes this safe is one order of writing: **whatever writes two runs of a tree writes the upper one first, then the
lower one, then the invocation between them.** Starting, ending and cancelling all do. A run that ends locks its open
calls as it reads them, so one being claimed at that moment is waited for; that holds for every run, also on a host that
does not delegate. So a child being started when
its parent is cancelled either finds the parent ended and is not started, or is there to be cancelled; and a worker
that dies half way has cancelled nothing.

The first write is an update, not a lock taken ahead of it. A host whose audit trail takes a lock of its own with
every write then takes that lock at the same place each time. The worker that completes a call keeps to it as well: it
reads its row without a lock and writes it under its lease, and when another write came in between it does both again.

**Pausing a run holds its children.** A pause is a person saying "wait while I look", and a tree that went on working
would make that untrue. While any run above it is paused, a child claims no step. As for the run itself, a step in
flight finishes, tool calls already asked for are not held, and deadlines go on. Nothing is written on the children, so
one paused by itself stays paused when its parent is resumed. A child whose time is up still ends, paused or not:
otherwise a forgotten pause would hold its parent's budget, and its parent, for good.

Closing the `delegate` invocation (cancelling it, or its deadline passing) ends the child at its next claim.

### 7. One child for one call

`dispatched` is written with the child. The call is refused when a child with its invocation's id exists, the child's
`run_key` is the invocation's, and `delegated_by_id` is unique in the database.

### 8. Trace

A child has its parent's `correlation_id`, and a `traceparent` in its parent's trace: the host's own value when it
belongs to that trace, otherwise the `delegate` invocation's, or the parent's.

## Consequences

* The parent's `budget_spent` includes its children. Its own counters (`prompt_tokens_used` and the others) do not:
  `delegated["spent"]` holds theirs. A report that sums `budget_spent` over every run counts a child twice.
* A parent waits for its children. A child has no way to talk to it on the way.
* A person, or a host's job, that cancels a child while a sibling starts or ends can be told the record is stale, and
  asks again, as on any host that locks a row it writes. A step does so by itself.
* A child carries no `mission_id`: the mission's done-condition decides about the parent, with the child's report as
  one of its tool results.
* The parent cannot open a handle yet. It is there for the person, or the check, that follows a claim back.

## Not chosen

* **Comparing versions only where an approval is asked for.** The call that needs no approval was still asked for with
  one version in mind, and one rule is easier to rely on than two.
* **Starting the version the call was made for after another was published.** Runs already started on it do go on, but
  a new one would start on what its owner has replaced.
* **Cutting a request down to what is allowed.** Quieter, and it hides from the model what it did not get.
* **Holding every grant on the root's row.** One place to look, but every end of a grandchild would then write three
  runs, and the bound is the same.
* **Letting a child wait for more budget.** A person would extend a run they did not start, while its parent waits.
* **Leaving children running while a parent is paused.** Simpler, and not what "pause" says.
* **A savepoint around the hold, to retry inside the transaction.** It ties the package to one database.

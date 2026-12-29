<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# What the host supplies

This package ships declarations that a host application turns into resources. The split below is the design; of the
package's side, the effects declaration, the invocation fragment with its behaviours, agent versions and durable agent
runs are built.

| Concern | The package declares | The host supplies |
|---|---|---|
| Base resource and data layer | Nothing. Fragments assume an Ash resource whose data layer supports filtered updates | Its base resource, the `postgres` block, table and repo |
| Attributes, calculations, lifecycle | Attributes, calculations and a state machine on each fragment, and identities on columns that are not tenant columns | Tenant and ownership columns, and the encryption of attributes the fragments mark `sensitive?` |
| Actions | The actions of each fragment, with their changes and validations | Which actors may call which action, and the code interfaces on its own domain |
| Executing principal | A behaviour asking who an invocation or a run executes as, who prechecks a request as its principal, who may start an agent and who requests a run's tool calls (`AshAgent.ExecutionIdentity`) | An implementation built from the host's own grants. Without `precheck_actor/1` a live request is not prechecked; implement it and the request is checked against the action and the principal's authority before anyone is asked to approve it |
| Models | A behaviour asking which model and transport a run's step calls (`AshAgent.Runtime`) | An implementation over its own model profiles and call records |
| A run that cannot go on | What the model sees before each call, and a run parked for a person: `prepare_messages/2` may answer `{:park, :needs_person, reason}` (a string, or an `AshAgent.Run.Park` with a kind, a detail and evidence), `resume` lifts the park and may carry the person's `note`, parks are capped by `max_parks`, and `AshAgent.Run.person_held/0` names what only a person lifts | The rule that decides a run is stuck (`AshAgent.Loop` is a ready one), the person who resumes it, and a sweep of its own, if it keeps one, that leaves `person_held/0` alone |
| Argument digests | HMAC-SHA256 over canonical JSON (`AshAgent.Digest`) | The key, through `AshAgent.DigestKey` |
| Approvals | The binding (`authorization_details`, digests), the state that waits for a decision, and which person decides (`AshAgent.Approval.Posture`) | An implementation over the host's approval mechanism, attached as changes to `request` and `apply_decision` |
| Approval postures | The rule: `AshAgent.Approval.Posture`, the `approval_basis` each approval records, and `AshAgent.Approval.PostureFragment` for the tenant row | Facts about its people through `AshAgent.Approval.Authority` (named `authority` in the `invocation` section): the posture in force, who holds or has ever held a role, its administrator role, its platform operators |
| Tenancy | None. Actions never read a tenant themselves | A `multitenancy` block, usually through its base resource |
| Policies | None | All of them |
| Triggers and workers | The trigger names the actions expect (`:execute`, `:reconcile`, `:step`, `:recover`), and a template in `usage-rules.md` | The `oban` blocks: worker and scheduler modules, queues, schedules, the default actor |
| Failure | Typed failure classes, `AshAgent.BusinessError`, and the `AshAgent.FailureClass` protocol | An implementation of the protocol for its own error types |
| Unknown outcomes | Reconciliation by the target's `reconcile_with` lookup, by callback, and the states that wait for a person | The task a person settles an unknown outcome with, and the change that reads it |
| Delegation | Opt-in: the `delegate` action, the parent reference, the narrowing and the shared budget (`AshAgent.Delegation`) | The fragment on its run resource, the effects and policies of `delegate`, and a start grant for each agent a person's agents may start |
| A run that ended, continued | `continue`: a new run that carries on from one that completed or failed, from its conversation and a person's note, under the same version, mission and subject, once per ended run; the ended run is left as it was | Who may continue which run (its policy), and the migration for `continued_from_id` and its unique index |
| A run that completed, accepted | `accept`: a person's acceptance of a completed run, bound to a digest, recorded once (`accepted_digest`, `accepted_by`, `accepted_at`) | The digest of what the person reads, who may accept (its policy), the check that compares `accepted_digest` before it uses the run's work, and the migration for the columns |
| How a run is doing | The rule: `AshAgent.Run.Reading`, a pure function over recorded facts | The facts, read as the person asking, what only it knows (whether a person has decided a task), and its limits |
| Audit | Nothing | Whatever audit trail it keeps |
| Effects | The `effects` declaration (`AshAgent.Effects`), its verifiers, and a domain check that exposed tools are declared | A declaration on each action it exposes or governs |

## Example: a clinic

A clinic's application checks clinicians' credentials. An agent drafts a request to a licensing board for a clinician
whose licence is about to expire. The clinic's application includes the invocation fragment on its own resource, on its
own base resource and in its own tenant, writes the policy that only credentialing staff may approve such a request,
and declares the trigger that sends the request once it is approved. The package records the request, waits for the
approval and runs the request at most once.

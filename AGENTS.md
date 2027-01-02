<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# AGENTS.md

This is `ash_agent`, governed invocations and durable agent runs for Ash Framework hosts, packaged as a dependency.

## Agent constitution

This repository follows `AGENT_PRINCIPLES.md` v1.5, the agent constitution of the ai-sdlc platform:
<https://github.com/lukegalea/ai-sdlc/blob/master/AGENT_PRINCIPLES.md>. That file is the root policy for every agent
session here. This file adds the rules of this repository only. It does not replace or weaken the root policy. If a
rule here contradicts a security rule there, stop and ask a human. The link opens only for people with access to the
ai-sdlc repository. If you cannot open it, these rules from it still apply:

- Do not approve your own work. A human approves every merge and every release.
- Do not put a secret in a file, a commit, a log, or a prompt.
- Do not publish anything outside this repository without human approval.
- Do not say that work is verified unless a CI result shows it.

## Project guidelines

- The package ships declarations: Spark fragments, an extension and behaviours. The host application supplies the base
  resource, data layer, tenancy, ownership, policies, ash_oban triggers, audit and encryption. Never add any of those to
  a fragment.
- Nothing here may refer to Phoenix or to a particular application. `scripts/check-boundary.sh` fails CI on a
  reference to a `Phoenix*`, `AshEnterprise*` or `AshBpmn*` module, or on a new path to a Phoenix package in the
  dependency tree. See `documentation/topics/the-boundary.md`.
- No mix tasks. The `ash_agent.` task namespace belongs to another tool.
- Examples in code, tests and documentation use a generic clinic scenario.
- The test host in `test/support` is plain `Ash.Resource` on Postgres. Generate its migrations with
  `MIX_ENV=test mix ash.codegen <name>`; do not write migrations by hand.
- Run everything inside devenv: `devenv up -d` starts the test database, `devenv shell -- <command>` runs a command.

## Before you finish

CI runs `mix format --check-formatted`, `mix credo --strict`, `mix compile --force --warnings-as-errors` (test and
dev), `mix test` against Postgres 16, `mix ash.codegen --check`, `mix dialyzer`, `mix docs`,
`mix deps.unlock --check-unused`, `mix deps.audit`, `mix hex.audit`, `scripts/check-boundary.sh`,
`scripts/check-boundary-self-test.sh` and a REUSE check. Run them before you finish.

`scripts/check-usage-rules` also fails when a change to what `lib/` offers its callers (functions, options, actions,
tasks, refusals) leaves `usage-rules.md` as it was. Update the rules in the same pull request; only when callers need no
new rule, end the commit message with `Usage-rules: unchanged, <why>`.

## Independent review

The `independent-review` check needs a review of exactly the pull request's head commit, by a person or a session that
did not write the change. It is recorded as a comment on the pull request by the repository owner's account, and the
comment's first line is exactly one of:

```
Independent review at <40-character sha>: pass
Independent review at <40-character sha>: changes needed
```

The sha is the full one of the head commit that was reviewed (`gh pr view <n> --json headRefOid`). Nothing else may
be on that line: no bold, quote, code block or short sha. What was checked goes below it. The status is pending until
there is a `pass` for the head commit, pending again after every push, and red after a later `changes needed`. A new
`pass` comment turns it green again; an edited or deleted comment is read again. A pull request that holds only
Dependabot's own commits, committed and signed by GitHub with no co-author, needs no review, unless it changes the
check's own workflow or script.

It stops accidents, not someone determined: whoever can comment as the owner can record a review that never happened. It records a review; a human still
approves the merge.

- **Pull requests opened before the check existed** have no status until their next push or comment. Recording the
  review is enough.
- **A pull request from a fork, or with a merge conflict,** has no status after a push until there is a comment: GitHub
  gives the first a token that can only read, and runs nothing for the second. For a pull request
  from a fork, comment first: the status is set by a comment. Recording the review is enough.
- **A pull request moved to another base branch needs a new review,** of the same commit against the new base. The
  status belongs to the commit and does not change by itself, so do not merge on the old one.
- **`gh pr checks --watch` waits for the review too.** To wait for CI alone, use `gh run watch <run-id>`.
- **The status is `error`, or does not change after a comment.** Look at the newest run
  (`gh run list --workflow independent-review.yml`) and run it again (`gh run rerun <run-id>`). It reads the head commit
  and the comments afresh. A rerun uses the version of the check it first ran with; a new comment uses the one on `main`.
- **The check itself is broken.** Its script runs from `main`, so a pull request that fixes it cannot turn itself green. The
  owner takes `independent-review` off the required checks, the fix is reviewed and merged, and the owner puts it back.
  The required checks are in the repository's `main-guard` ruleset:

  ```bash
  # Take it off, saving the ruleset as it is now. Note the file's name, in case the shell is closed:
  saved="$(mktemp)" && echo "$saved"
  gh api repos/lukegalea/ash_agent/rulesets/29734755 \
    --jq '{name, target, enforcement, conditions, bypass_actors, rules}' > "$saved"
  jq '(.rules[] | select(.type == "required_status_checks").parameters.required_status_checks)
      |= map(select(.context != "independent-review"))' "$saved" |
    gh api -X PUT repos/lukegalea/ash_agent/rulesets/29734755 --input -
  # Put it back. This writes the whole ruleset as it was saved, so it undoes changes made to it in between:
  gh api -X PUT repos/lukegalea/ash_agent/rulesets/29734755 --input "$saved" && rm "$saved"
  ```

The rules are at the top of `.github/independent-review/independent_review.py`. The same script and workflow are in
several repositories: change them together.

## Generated sections

This repository does not run `mix usage_rules.sync` today. If it starts to, the task adds its own section at the end
of this file, between its `usage-rules-start` and `usage-rules-end` markers. Do not edit text inside those markers.
Keep the rules of this repository above them.

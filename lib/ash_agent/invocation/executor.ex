# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Executor do
  @moduledoc """
  Runs a ready invocation: claim, commit, run, record under the fence.

    1. **Claim** (`claim/3`, its own transaction): takes the next lease epoch. Of two
       workers holding the same row, one claims and the other ends with `:skipped`. A
       row whose target is declared differently now from when it was requested, or whose
       approval no longer holds (`AshAgent.Invocation.Approval`), becomes `stale` at the
       claim, and ends with `:stale`; its target never runs.
    2. **Identity** (`c:AshAgent.ExecutionIdentity.actor_for/1`): the actor to run as is
       built afresh from the row's principal. A principal with no authority now fails the
       row as `:denied`, with `error_code` `"no_authority"` (followed by the host's reason
       when that is an atom, as in `"no_authority: inactive"`); the target does not run.
    3. **Run and record** (`run_claimed/2`), on the path the target's current
       declaration names, which the claim checked is the one requested:
       * a target that writes only to this application (`open_world: false`) runs in one
         transaction with its completion. The completion is filtered on the claimed
         epoch, so a worker whose lease was taken over in the meantime matches no row,
         and its transaction rolls back with the target's effect in it: exactly one
         committed effect, whichever worker wins. An expired lease means the effect did
         not happen, so the row is made ready again. When another write to the row came
         between reading and completing it (it was asked to cancel), and when a `delegate`
         call (`AshAgent.Delegation`) lost to another write of the run that asked, the
         transaction is rolled back and the target run again at once, under the same claim;
       * a target that reaches outside runs with no transaction open, and its outcome is
         recorded under the fence afterwards. An idempotent one is given the invocation
         key (`context.ash_agent.invocation_key`) to send as the outside service's
         idempotency key, so a second call after an expired lease is deduplicated there.
         One that is not idempotent is never called twice for one claim: an error that
         leaves its effect in doubt, or a lease that expires with no outcome recorded,
         makes the row `outcome_unknown` for reconciliation (`AshAgent.Invocation.Reconciler`).
         While the call is out its worker renews the lease (`renew_lease`), so a call slower
         than its lease is not taken for one whose worker died;
       * a target that hands its work on returns an `AshAgent.Invocation.Dispatch`: the
         row becomes `dispatched` and waits, with no lease, until its deadline.
    4. A target that fails is classified (`AshAgent.Invocation.Failure`): a transient
       failure makes the row `ready` again after a backoff (`defer`) until the host's
       `max_attempts`; one whose effect is in doubt on an outside target that is not
       idempotent makes it `outcome_unknown`; anything else fails it with its class.
       A subject the executing actor can no longer reach is `:denied`; one that is gone
       is `:rejected`. An outside target that had started is classified with
       `AshAgent.Invocation.Failure.classify_started/1`: an error the host did not
       classify, or a raise, leaves its effect in doubt.
    5. An approved row's subject is compared, on the record the target is about to
       write, with the version the approval bound: another version makes the row
       `stale`, and nothing runs.
    6. A row an earlier attempt of which may have reached outside never ends as though
       nothing ran: where this attempt ends before its target runs (no authority, a
       target that no longer resolves, a subject out of reach or changed), it becomes
       `outcome_unknown` for reconciliation.

  A ready row of a run that is not live (`mode` `:eval` or `:shadow`) whose target is not
  a read that stays inside (`AshAgent.Invocation.Changes.Claim.runs?/1`) is neither
  claimed nor run: `simulate` answers it from the run's fixture for its target, ending
  `:succeeded` or, with no fixture, `:failed`.

  Every function returns `{:ok, outcome}` with `outcome` one of `outcomes/0`: `:succeeded`,
  `:failed`, `:deferred` (ready again after a backoff), `:dispatched`,
  `:outcome_unknown`, `:skipped` (not claimable), `:superseded` (the lease was lost
  before completing) and `:stale` (the target changed since the request, or its
  approval no longer holds).
  `opts` carry the actor and tenant the invocation row is read and written with: the
  machinery's, not the target's.
  """

  require Ash.Query
  require Logger

  alias AshAgent.Delegation.{Child, Refusal}

  alias AshAgent.Invocation.{
    Changes.Claim,
    Dispatch,
    Failure,
    Info,
    LeaseLost,
    LeaseRenewal,
    Target
  }

  # How often a completion is made again while other writes to its row come first. Every time
  # one of them was made, so it ends.
  @attempts 50

  # How much of a refusal's reason is kept and read back to the model.
  @max_reason 1_000

  @outcomes [
    :succeeded,
    :failed,
    :deferred,
    :dispatched,
    :outcome_unknown,
    :skipped,
    :superseded,
    :stale
  ]

  @type outcome ::
          :succeeded
          | :failed
          | :deferred
          | :dispatched
          | :outcome_unknown
          | :skipped
          | :superseded
          | :stale

  @doc "Every outcome `execute/3` can return."
  @spec outcomes() :: [outcome()]
  def outcomes, do: @outcomes

  @doc "Claims the row with id `id` and runs it. The `:execute` action's whole job."
  @spec execute(Ash.Resource.t(), Ash.UUID.t(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def execute(resource, id, opts) do
    case Ash.get(resource, id, Keyword.put(opts, :not_found_error?, false)) do
      {:ok, nil} ->
        {:ok, :skipped}

      {:ok, %{status: :ready} = row} ->
        if Claim.runs?(row), do: claim_and_run(row, opts), else: simulate(row, opts)

      {:ok, row} ->
        claim_and_run(row, opts)

      {:error, error} ->
        {:error, error}
    end
  end

  defp claim_and_run(row, opts) do
    case claim(row, opts) do
      {:ok, claimed} -> traced(claimed, opts)
      {:error, :not_claimable} -> {:ok, :skipped}
      {:error, :stale} -> {:ok, :stale}
      {:error, :outcome_unknown} -> {:ok, :outcome_unknown}
      {:error, error} -> {:error, error}
    end
  end

  # Running the claimed row as an `[:ash_agent, :invocation, :execute]` span
  # (`AshAgent.OpenTelemetry`).
  defp traced(claimed, opts) do
    metadata = %{invocation: claimed}

    :telemetry.span([:ash_agent, :invocation, :execute], metadata, fn ->
      result = AshAgent.Sealed.raised(claimed.__struct__, fn -> run_claimed(claimed, opts) end)
      {result, Map.put(metadata, :result, AshAgent.Sealed.result(result, claimed.__struct__))}
    end)
  end

  # A row of a run that is not live, whose target is not a read: answered from the run's
  # fixtures, never claimed, never run. First the provide seam (ADR 0101): a declared
  # need with no provider in scope refuses the row `failed` / `:denied` /
  # `"not_provided"` — recorded, never raised out of the executor (its totality
  # invariant: every failure class lands in a governed state). In `:live` this path
  # never runs, and providers are not consulted.
  defp simulate(row, opts) do
    case AshAgent.Provide.check_needs(row_effect_needs(row), Map.get(row, :target)) do
      {:ok, refusal} when is_map(refusal) ->
        row
        |> Ash.Changeset.for_update(:simulate, %{refusal: refusal}, opts)
        |> Ash.update()
        |> case do
          {:ok, %{status: status}} -> {:ok, status}
          {:error, error} -> if lost_claim?(error), do: {:ok, :skipped}, else: {:error, error}
        end

      :ok ->
        with {:ok, result} <- fixture(row, opts) do
          row
          |> Ash.Changeset.for_update(:simulate, %{result: result}, opts)
          |> Ash.update()
          |> case do
            {:ok, %{status: status}} -> {:ok, status}
            {:error, error} -> if lost_claim?(error), do: {:ok, :skipped}, else: {:error, error}
          end
        end
    end
  end

  # the declared needs of the invocation's effects snapshot, as atoms (the
  # snapshot carries them only when the declaration names any)
  defp row_effect_needs(%{effects: %{"needs" => needs}}) when is_list(needs),
    do: needs

  defp row_effect_needs(_row), do: []

  defp fixture(%{run_id: run_id, target: target} = row, opts) when is_binary(run_id) do
    row.__struct__
    |> Info.run()
    |> Ash.Query.filter(id == ^run_id)
    |> Ash.Query.select([:fixtures])
    |> Ash.read_one(tenant: opts[:tenant], authorize?: false)
    |> case do
      {:ok, %{fixtures: fixtures}} -> {:ok, Map.get(fixtures || %{}, target)}
      {:ok, nil} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp fixture(_row, _opts), do: {:ok, nil}

  @doc """
  Claims `row`. `claim_opts` may set `:lease_for` in milliseconds.

  The claimed row carries, in its metadata (`:lease_token`), a secret made for this
  claim: only its digest is stored on the row, and `context/1` hands it to the target,
  so a governed target (`AshAgent.Validations.Governed`) runs for this executor and for
  no caller who merely knows the row.

  `{:error, :not_claimable}` when the row is not ready and holds no expired lease it may
  take over, or when another claim took it first. `{:error, :stale}` when its target is
  declared differently now from when it was requested, or its approval no longer holds:
  the claim has made the row `stale`, and it must not run. `{:error, :outcome_unknown}`
  when the same is found of a row an earlier attempt of which may have reached outside:
  the claim has left it for reconciliation.
  """
  @spec claim(Ash.Resource.record(), keyword(), keyword()) ::
          {:ok, Ash.Resource.record()}
          | {:error, :not_claimable | :stale | :outcome_unknown | term()}
  def claim(row, opts, claim_opts \\ []) do
    if Claim.claimable?(row, DateTime.utc_now()) do
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      input =
        claim_opts
        |> Keyword.take([:lease_for])
        |> Map.new()
        |> Map.put(:lease_token_digest, token_digest(token))

      row
      |> Ash.Changeset.for_update(:claim, input, opts)
      |> Ash.update()
      |> case do
        {:ok, %{status: :stale}} ->
          {:error, :stale}

        {:ok, %{status: :outcome_unknown}} ->
          {:error, :outcome_unknown}

        {:ok, claimed} ->
          {:ok,
           claimed
           |> Ash.Resource.put_metadata(:lease_token, token)
           |> Ash.Resource.put_metadata(:lease_for, lease_left(claimed))}

        {:error, error} ->
          if lost_claim?(error), do: {:error, :not_claimable}, else: {:error, error}
      end
    else
      {:error, :not_claimable}
    end
  end

  # What the claim left, so a lease the host's own change on `claim` set is the one renewed.
  defp lease_left(%{lease_expires_at: expires_at}),
    do: DateTime.diff(expires_at, DateTime.utc_now(), :millisecond)

  @doc "Runs a row this worker claimed, and records the outcome under its epoch."
  @spec run_claimed(Ash.Resource.record(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def run_claimed(claimed, opts) do
    resource = claimed.__struct__

    case Target.resolve(claimed.target) do
      {:ok, target} ->
        case Info.execution_identity(resource).actor_for(claimed) do
          {:ok, actor} -> run_as(claimed, target, actor, opts)
          {:error, reason} -> not_run(claimed, {:denied, no_authority(reason)}, opts)
        end

      {:error, _message} ->
        not_run(claimed, {:permanent, "target_unavailable"}, opts)
    end
  end

  defp run_as(claimed, target, actor, opts, attempts \\ @attempts) do
    args = stored_args(claimed, opts)

    target_opts = [
      actor: actor,
      tenant: opts[:tenant],
      context: action_context(claimed),
      preconditions: approved_preconditions(claimed)
    ]

    if target.effect.open_world? do
      renewal = LeaseRenewal.start(claimed, opts)

      outcome =
        try do
          watched(claimed, target, fn -> run_outside(claimed, target, args, target_opts) end)
        after
          LeaseRenewal.stop(renewal)
        end

      case outcome do
        {:ok, value} -> complete(claimed, completion(value), opts)
        {:not_run, reason} -> not_run(claimed, reason, opts)
        {:error, :raised} -> record_failure(claimed, {:indeterminate, "raised"}, nil, opts)
        {:error, error} -> record_failure(claimed, Failure.classify_started(error), error, opts)
      end
    else
      case run_with_completion(claimed, target, args, target_opts, opts) do
        {:ok, {:not_run, reason}} ->
          not_run(claimed, reason, opts)

        {:ok, outcome} ->
          {:ok, outcome}

        {:error, error} ->
          cond do
            lease_lost?(error) ->
              {:ok, :superseded}

            attempts > 1 and (moved?(claimed, error) or Child.contended?(target, error)) ->
              run_as(claimed, target, actor, opts, attempts - 1)

            # Nothing was recorded and nothing happened: the lease runs out and the row is
            # made ready again.
            moved?(claimed, error) ->
              {:error, error}

            true ->
              record_failure(claimed, Failure.classify(error), error, opts)
          end
      end
    end
  end

  # The target runs under its write footprint: a write outside it is reported as telemetry
  # (`AshAgent.Effects.Footprint.watch/4`) and goes ahead.
  defp watched(claimed, target, fun) do
    AshAgent.Effects.Footprint.watch(
      target.resource,
      target.action.name,
      Info.footprint_machinery(claimed.__struct__),
      fun
    )
  end

  # An outside target that raises is recorded like an error once it started: its effect
  # may have happened, and a raise left alone would leave the row to its lease and run
  # it again at every expiry.
  defp run_outside(claimed, target, args, target_opts) do
    Target.run(target, args, target_opts)
  rescue
    error ->
      Logger.error(
        "invocation target #{Target.name(target.resource, target.action.name)} raised: " <>
          AshAgent.Sealed.error(error, claimed.__struct__, __STACKTRACE__)
      )

      {:error, :raised}
  end

  # The preconditions an approval bound, which the target's subject must still match
  # when the target reads it; none for a row that needed no approval.
  defp approved_preconditions(%{approval_mode: :none}), do: []
  defp approved_preconditions(claimed), do: claimed.preconditions || []

  @doc false
  # The action context a target and its lookup run with: the invocation under `ash_agent`, and
  # its mode as `execution_context` only when the host's `invocation` section says to pass it.
  # The mode is the stored row's, which a request takes from its run and no caller can set.
  @spec action_context(Ash.Resource.record()) :: map()
  def action_context(invocation) do
    base = %{ash_agent: context(invocation)}

    if Info.pass_execution_context?(invocation.__struct__),
      do: Map.put(base, :execution_context, invocation.mode),
      else: base
  end

  @doc false
  # What a target and its lookup see of the invocation, under `context.ash_agent`. A row
  # this executor claimed adds the claim's secret, `lease_token`.
  @spec context(Ash.Resource.record()) :: map()
  def context(invocation) do
    base = %{
      invocation_id: invocation.id,
      invocation_key: invocation.invocation_key,
      lease_epoch: invocation.lease_epoch,
      # The run, step and tool call the invocation was requested from, as stored with it:
      # what `AshAgent.Lineage` reads. Not parsed out of the key, which a requester chooses.
      run_id: Map.get(invocation, :run_id),
      step_seq: Map.get(invocation, :step_seq),
      tool_call_id: Map.get(invocation, :tool_call_id)
    }

    case invocation.__metadata__[:lease_token] do
      token when is_binary(token) -> Map.put(base, :lease_token, token)
      _none -> base
    end
  end

  @doc false
  # The digest stored for a claim's secret: SHA-256, lowercase hex.
  @spec token_digest(String.t()) :: String.t()
  def token_digest(token), do: Base.encode16(:crypto.hash(:sha256, token), case: :lower)

  # The target's effect and its completion in one transaction. An exception in the
  # target rolls it back like an error does; it is recorded rather than left for the
  # lease to expire.
  defp run_with_completion(claimed, target, args, target_opts, opts) do
    [claimed.__struct__, target.resource]
    |> Enum.uniq()
    |> Ash.transact(fn ->
      with {:ok, value} <-
             watched(claimed, target, fn -> Target.run(target, args, target_opts) end),
           {action, input, outcome} = completion(value),
           {:ok, _done} <- complete_held(claimed, action, input, opts) do
        outcome
      end
    end)
  rescue
    error -> {:error, Ash.Error.to_ash_error(error, __STACKTRACE__)}
  end

  # The attempt ended before its target ran. A row an earlier attempt of which may have
  # reached outside does not end as though nothing ran: it is left for reconciliation.
  # Otherwise a subject changed since its approval makes it stale, and anything else is
  # recorded as the failure it is.
  defp not_run(claimed, reason, opts) do
    {class, code} = classified = not_run_class(reason)

    cond do
      Failure.attempted_outside?(claimed, claimed.attempt_count - 1) ->
        complete(claimed, {:mark_outcome_unknown, %{error_code: code}, :outcome_unknown}, opts)

      class == :stale ->
        complete(claimed, {:mark_stale, %{error_code: code}, :stale}, opts)

      true ->
        record_failure(claimed, classified, reason, opts)
    end
  end

  defp not_run_class(:subject_changed), do: {:stale, "subject_changed"}

  defp not_run_class({class, code} = classified) when is_atom(class) and is_binary(code),
    do: classified

  defp not_run_class(error), do: Failure.classify(error)

  defp completion(%Dispatch{} = dispatch) do
    {:dispatch,
     %{
       effect_ref: dispatch.effect_ref,
       effect_system: dispatch.effect_system,
       deadline_at: dispatch.deadline_at
     }, :dispatched}
  end

  # A NUL cannot be stored (`AshAgent.Storable`): the result is kept with each NUL marked.
  defp completion(summary),
    do: {:succeed, %{result: AshAgent.Storable.mark(summary)}, :succeeded}

  # `error` is what was classified: its reason in words, when it has one, is kept as content.
  defp record_failure(claimed, {_class, code} = classified, error, opts) do
    max_attempts = Info.max_attempts(claimed.__struct__)

    case Failure.next(classified, claimed.effects, claimed.attempt_count, max_attempts) do
      {:retry, delay} ->
        retry_at = DateTime.add(DateTime.utc_now(), delay, :millisecond)
        complete(claimed, {:defer, %{retry_at: retry_at, error_code: code}, :deferred}, opts)

      :unknown ->
        complete(
          claimed,
          {:mark_outcome_unknown, %{error_code: code}, :outcome_unknown},
          opts
        )

      :fail ->
        input = %{failure_class: Failure.recorded_class(classified), error_code: code}
        complete(claimed, {:fail, Map.merge(input, details(error)), :failed}, opts)
    end
  end

  # Passed only when there is one, so a failure without a reason writes what it always has.
  defp details(error) do
    case Failure.reason(error) do
      nil ->
        %{}

      reason ->
        message = reason |> AshAgent.Storable.mark() |> String.slice(0, @max_reason)
        %{rejection_details: %{"errors" => [%{"message" => message}]}}
    end
  end

  # Completes in a transaction of its own; again when another write to the row came first.
  defp complete(claimed, {action, input, outcome} = completion, opts, attempts \\ @attempts) do
    claimed.__struct__
    |> Ash.transact(fn -> complete_held(claimed, action, input, opts) end)
    |> case do
      {:ok, _done} ->
        {:ok, outcome}

      {:error, error} ->
        cond do
          lease_lost?(error) ->
            {:ok, :superseded}

          attempts > 1 and moved?(claimed, error) ->
            complete(claimed, completion, opts, attempts - 1)

          true ->
            {:error, error}
        end
    end
  end

  @doc false
  # Renews the lease of a row this worker claimed, for `AshAgent.Invocation.LeaseRenewal`.
  # `:lost` when the claim no longer holds it.
  @spec renew(Ash.Resource.record(), pos_integer(), keyword()) :: :ok | :lost | {:error, term()}
  def renew(claimed, milliseconds, opts) do
    claimed.__struct__
    |> Ash.transact(fn ->
      complete_held(claimed, :renew_lease, %{lease_for: milliseconds}, opts)
    end)
    |> case do
      {:ok, _renewed} -> :ok
      {:error, error} -> if lease_lost?(error), do: :lost, else: {:error, error}
    end
  end

  # Inside a transaction: reads the row again, so the write starts from what is committed now,
  # then writes filtered on the claimed epoch. The read takes no lock. On a host that takes a
  # lock of its own with every write (an audit log written in order), a row locked here would be
  # held while the write waits for that lock, and whoever holds it and wants the row would wait
  # for this: a run being cancelled, say. What the lock would have kept out is refused by the
  # write instead: a lease that was taken over, by its filter, and on a host that locks each
  # version of a row, any other write, after which this is done again (`moved?/2`).
  defp complete_held(claimed, action, input, opts) do
    resource = claimed.__struct__

    resource
    |> Ash.Query.filter(id == ^claimed.id)
    |> Ash.read_one(opts)
    |> case do
      {:ok, %{status: :executing, lease_epoch: epoch} = current}
      when epoch == claimed.lease_epoch ->
        current
        |> Ash.Changeset.for_update(action, Map.put(input, :epoch, epoch), opts)
        |> Ash.update()

      {:ok, _moved_on} ->
        {:error, LeaseLost.exception(id: claimed.id, epoch: claimed.lease_epoch)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc false
  # The arguments the row was requested with. A host that seals `args` turns the
  # attribute into a calculation that opens it.
  @spec stored_args(Ash.Resource.record(), keyword()) :: map()
  def stored_args(invocation, opts) do
    if Ash.Resource.Info.attribute(invocation.__struct__, :args),
      do: invocation.args || %{},
      else: Ash.load!(invocation, [:args], opts).args || %{}
  end

  # The host's reason, when it is a plain name, says why the principal has no authority
  # now: an inactive account, a revoked grant. Anything else stays out of the row.
  defp no_authority(reason)
       when is_atom(reason) and not is_nil(reason) and not is_boolean(reason),
       do: String.slice("no_authority: #{reason}", 0, 256)

  defp no_authority(_reason), do: "no_authority"

  defp lease_lost?(%LeaseLost{}), do: true
  defp lease_lost?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &lease_lost?/1)
  defp lease_lost?(_error), do: false

  # Another write to the claimed row came between reading it and writing it: a cancellation
  # recorded on it, or a takeover, which the next reading tells apart. The transaction rolled
  # back, so doing it again repeats nothing. A stale record of any other resource is the
  # target's own failure.
  defp moved?(%resource{}, %Ash.Error.Changes.StaleRecord{resource: resource}), do: true

  defp moved?(claimed, %{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &moved?(claimed, &1))

  defp moved?(_claimed, _error), do: false

  # A write that matched no row (the epoch or the version moved on), or a claim of a row
  # that is no longer claimable.
  defp lost_claim?(%Ash.Error.Changes.InvalidAttribute{field: :status}), do: true
  defp lost_claim?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &lost_claim?/1)
  defp lost_claim?(error), do: Refusal.stale?(error)
end

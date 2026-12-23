# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.ClaimStep do
  @moduledoc """
  The `claim_step` action's work, after its filter and `optimistic_lock(:lease_epoch)`.

  A paused run is not claimable: the claim is filtered on `paused_at`. Nor is a run waiting on
  its budget or a limit (only its host lifts those), or a parked one (`AshAgent.Run.park_reasons/0`:
  only a person's `resume` lifts that).
  Otherwise the claim reads the pinned version and decides, in this order:

    * the deadline has passed: `failed` with `:timeout`, `"deadline_passed"`;
    * the pinned version has drifted (`AshAgent.AgentVersion.Definition.check_pinned/1`):
      `failed` with `:permanent`, `"definition_drift"`; the run never offers a tool that
      is not the one that was approved;
    * the run has made `max_steps` model calls, or `max_tool_calls` tool calls:
      `waiting` on `:limit`;
    * a run under a mission has spent a meter of its envelope (`envelope`): `waiting` on
      `:limit`, with `"envelope_<meter>"`, until its host extends it (`extend_envelope`);
    * the run has spent its token budget: `waiting` on `:budget`;
    * otherwise `running`, with a lease of `lease_for` milliseconds.

  On a resource that delegates (`AshAgent.Delegation`), what a run's children used or hold of a
  meter counts as used, and a child is claimed differently:

    * when the invocation that started it no longer waits for it: `cancelled`, with
      `"delegation_over"`;
    * while it or a run above it is paused, not at all, unless its time is up or its invocation
      no longer waits: a pause does not keep a budget held for good;
    * where another run waits on a limit or its budget, it ends: `failed` with `:budget` and
      the same code. Reaching its tool calls does not end it: every further call is refused,
      and it may still answer.

  The epoch is taken by the action's `optimistic_lock`, so two claims from one reading
  cannot both win. The version read is put in the claimed run's metadata
  (`:agent_version`) for the step.
  """

  use Ash.Resource.Change

  require Ash.Expr

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Delegation.Child
  alias AshAgent.Run.{Calculations.NeedsStep, Changes.Resume, Info}

  @impl true
  def change(changeset, _opts, _context) do
    data = changeset.data

    cond do
      data.status == :waiting and data.blocked_on in [:budget, :limit, :review] ->
        Ash.Changeset.add_error(changeset,
          field: :blocked_on,
          message: "the run waits on its %{blocked_on}; only its host lifts that",
          vars: [blocked_on: data.blocked_on]
        )

      Resume.parked?(data) ->
        Ash.Changeset.add_error(changeset,
          field: :blocked_on,
          message: "the run is parked (%{blocked_on}); only a person resuming it lifts that",
          vars: [blocked_on: data.blocked_on]
        )

      true ->
        changeset
        |> unless_paused(not Child.child?(data))
        |> Ash.Changeset.before_action(&decide/1)
    end
  end

  # In the update's own filter, so a claim that races a pause takes the step before it or not
  # at all.
  defp unless_paused(changeset, true),
    do: Ash.Changeset.filter(changeset, Ash.Expr.expr(is_nil(paused_at)))

  defp unless_paused(changeset, false), do: changeset

  defp decide(changeset) do
    run = changeset.data

    case Ash.get(Info.agent_version(changeset.resource), run.agent_version_id,
           tenant: changeset.tenant,
           authorize?: false
         ) do
      {:ok, version} ->
        changeset
        |> decide(run, version)
        |> Ash.Changeset.after_action(fn _changeset, claimed ->
          {:ok, Ash.Resource.put_metadata(claimed, :agent_version, version)}
        end)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp decide(changeset, run, version) do
    limits = Map.new(version.limits || %{}, fn {key, value} -> {to_string(key), value} end)
    now = DateTime.utc_now()
    child? = Child.child?(run)

    cond do
      child? and over?(changeset, run) ->
        finish(changeset, :cancelled, blocked_on: nil, error_code: "delegation_over")

      run.deadline_at && DateTime.compare(run.deadline_at, now) != :gt ->
        finish(changeset, :failed, failure_class: :timeout, error_code: "deadline_passed")

      true ->
        changeset |> unless_paused(child?) |> decide(run, version, limits, now, child?)
    end
  end

  defp decide(changeset, run, version, limits, now, child?) do
    spent = spent_meter(run, child?)

    cond do
      match?({:error, _}, Definition.check_pinned(version, draft?: run.mode != :live)) ->
        finish(changeset, :failed, failure_class: :permanent, error_code: "definition_drift")

      reached?(run.step_count, limits["max_steps"]) ->
        park(changeset, child?, :limit, "max_steps")

      not child? and reached?(used(run, "tool_calls"), limits["max_tool_calls"]) ->
        park(changeset, child?, :limit, "max_tool_calls")

      spent ->
        park(changeset, child?, :limit, "envelope_#{spent}")

      reached?(run.budget_spent, run.budget_limit) ->
        park(changeset, child?, :budget, "token_budget")

      true ->
        changeset
        |> unless_held(child?)
        |> AshStateMachine.transition_state(:running)
        |> Ash.Changeset.force_change_attributes(%{
          blocked_on: nil,
          error_code: nil,
          claims_since_turn: run.claims_since_turn + 1,
          lease_expires_at:
            DateTime.add(now, Ash.Changeset.get_argument(changeset, :lease_for), :millisecond)
        })
    end
  end

  # A run waits for its host to lift a limit. A child has only what it was given: it ends.
  defp park(changeset, false, blocked_on, code),
    do: finish(changeset, :waiting, blocked_on: blocked_on, error_code: code)

  defp park(changeset, true, _blocked_on, code),
    do: finish(changeset, :failed, blocked_on: nil, failure_class: :budget, error_code: code)

  # In the update's own filter, so a claim that races a pause of the run above takes the step
  # before the pause or not at all.
  defp unless_held(changeset, false), do: changeset

  defp unless_held(changeset, true) do
    held = NeedsStep.held(changeset.resource)
    Ash.Changeset.filter(changeset, Ash.Expr.expr(not (^held)))
  end

  defp over?(changeset, run) do
    case Ash.get(Info.invocation(changeset.resource), run.delegated_by_id,
           tenant: changeset.tenant,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{status: :dispatched, cancel_requested_at: nil}} -> false
      {:ok, _closed_or_gone} -> true
      {:error, _unreadable} -> false
    end
  end

  defp finish(changeset, state, attributes) do
    changeset
    |> AshStateMachine.transition_state(state)
    |> Ash.Changeset.force_change_attributes(
      attributes
      |> Map.new()
      |> Map.put(:lease_expires_at, nil)
    )
  end

  # The first meter of a run's envelope it has spent, or nil.
  defp spent_meter(run, child?) do
    envelope = run.envelope || %{}

    if(child?, do: [], else: ["tool_calls"])
    |> then(&(["prompt_tokens", "output_tokens"] ++ &1))
    |> Enum.find(&reached?(used(run, &1), envelope[&1]))
  end

  defp used(run, meter), do: Child.used(run, meter)

  defp reached?(count, limit) when is_integer(limit), do: count >= limit
  defp reached?(_count, _no_limit), do: false
end

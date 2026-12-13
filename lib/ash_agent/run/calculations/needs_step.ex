# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Calculations.NeedsStep do
  @moduledoc """
  Whether a run has a step to take now: it is `queued`, or it is `waiting` on its tool
  calls and none of its invocations is still open (`AshAgent.Invocation.open_statuses/0`).
  A paused run (`paused_at`) has none.

  On a resource that delegates (`AshAgent.Delegation`; the `run` option names it), a child has
  none while a run above it is paused, and has one, whatever it waits for and paused itself or
  not, once its time is up or the invocation that started it no longer waits: that claim ends it.

  Derived, never counted: nothing has to remember to decrement it on every way an
  invocation can end, so a missed wake-up costs a sweep's delay and never parks a run
  for good. It is an expression over the host's invocation resource (the `run`
  section's `invocation`, passed as the `invocation` option by
  `AshAgent.Run.Transformers.AddNeedsStep`), so a trigger's `where` and a read can
  filter on it.
  """

  use Ash.Resource.Calculation

  require Ash.Expr

  @open AshAgent.Invocation.open_statuses()

  @impl true
  def expression(opts, _context) do
    open = %Ash.Query.Exists{
      path: [],
      resource: opts[:invocation],
      expr: Ash.Expr.expr(run_id == parent(id) and status in ^@open),
      at_path: [],
      related?: false
    }

    next =
      Ash.Expr.expr(
        status == :queued or
          (status == :waiting and blocked_on in [:tools, :human] and not (^open))
      )

    case opts[:run] do
      nil ->
        Ash.Expr.expr(is_nil(paused_at) and ^next)

      run ->
        over = over(opts[:invocation])
        held = held(run)
        Ash.Expr.expr((is_nil(paused_at) and ^next and not (^held)) or ^over)
    end
  end

  @doc false
  # Whether a run above the child is paused (`AshAgent.Delegation`). False for a run with no
  # parent.
  def held(run) do
    %Ash.Query.Exists{
      path: [],
      resource: run,
      expr:
        Ash.Expr.expr(
          (id == parent(parent_run_id) or id == parent(root_run_id)) and not is_nil(paused_at)
        ),
      at_path: [],
      related?: false
    }
  end

  # Whether an unfinished child's delegation is over: its time is up, or the invocation that
  # started it no longer waits for it. Its step is then to end, whatever it was waiting for.
  defp over(invocation) do
    wanted = %Ash.Query.Exists{
      path: [],
      resource: invocation,
      expr:
        Ash.Expr.expr(
          id == parent(delegated_by_id) and status == :dispatched and is_nil(cancel_requested_at)
        ),
      at_path: [],
      related?: false
    }

    Ash.Expr.expr(
      not is_nil(parent_run_id) and status in [:queued, :waiting] and
        (deadline_at <= now() or not (^wanted))
    )
  end
end

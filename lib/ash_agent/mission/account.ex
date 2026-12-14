# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Account do
  @moduledoc """
  A mission's envelope as one account its runs draw on, whatever their number and order.

  A person approves an envelope for the mission, not for each run of it. Of each meter a
  mission limits, some is:

    * **held** by runs that have not ended: a run is given all that is free when it starts
      (its `envelope`), and holds it until it ends;
    * **spent** by runs that have: what each used, its children's use included
      (`AshAgent.Delegation.Grant.used/1`). One cancelled while its worker may still be in a
      model call is charged all it held, until the call is settled or the worker's lease ends;
    * **free**: the rest, and what the next run is given.

  So a run that ends early gives back what it did not use, and a second run is refused while
  the first still holds everything, or once nothing is left. `"deadline"` is not a meter of
  the account: each run has that many seconds from its own start.

  Nothing is stored but a count of the runs started (`runs_started`). The rest is read off the
  runs' own rows, which are already written with every turn, so there is no second record to
  settle after a crash or to disagree with the first. Two starts at once each have to move the
  count they read (`count_run`): one does, and the other reads the account again.

  More than was approved can be spent in three ways. The first two are then counted as spent:

    * a model call is stopped before it is made, not while it runs, so a run's last call can
      overshoot its meter by what that call used;
    * a person may raise one run's envelope (`extend_envelope`): the raise is that run's
      alone, and what is left of it when the run ends is gone;
    * a call whose worker died before the answer ended is not counted, because nobody learns
      what it used.

  And the account knows only the runs it can read. A host that deletes a mission's finished
  runs, or whose primary read leaves some out, gives back what they spent.
  """

  import Ash.Expr, only: [expr: 1]

  require Ash.Query

  alias AshAgent.Delegation.{Child, Grant}
  alias AshAgent.Mission.Approval

  @meters ["prompt_tokens", "output_tokens", "tool_calls"]

  @attempts 5

  @typedoc "One meter: what was approved, and where it is."
  @type meter :: %{
          approved: pos_integer(),
          spent: non_neg_integer(),
          held: non_neg_integer(),
          free: non_neg_integer()
        }

  @doc """
  The account of `mission` over `runs`, all the runs that name it: each meter the mission
  limits. Pure.
  """
  @spec of(map(), [map()]) :: %{String.t() => meter()}
  def of(mission, runs) do
    {ended, working} = Enum.split_with(runs, &(&1.status in Child.final()))

    for {meter, approved} <- limits(mission), into: %{} do
      spent = Enum.sum_by(ended, &charged(&1, meter))
      held = Enum.sum_by(working, &holds(&1, meter, approved))

      {meter,
       %{approved: approved, spent: spent, held: held, free: max(approved - spent - held, 0)}}
    end
  end

  @doc """
  What a new run of `mission` is given of it: every meter's free amount, as the run's
  `envelope`. Called inside the start's transaction, for the run keyed `run_key`.

  Refused, with the reason, when a meter has nothing free, or the approval `mission` was read
  with is no longer the one it has.
  """
  @spec draw(Ash.Resource.record(), Ash.Resource.t(), String.t(), keyword()) ::
          {:ok, %{String.t() => pos_integer()}} | {:refused, String.t()} | {:error, term()}
  def draw(mission, run_resource, run_key, opts) do
    if limits(mission) == %{},
      do: {:ok, %{}},
      else: draw(mission, run_resource, run_key, opts, @attempts)
  end

  defp draw(_mission, _run_resource, _run_key, _opts, 0),
    do: {:refused, "other runs of the mission kept starting; start this one again"}

  defp draw(%resource{id: id} = mission, run_resource, run_key, opts, attempts) do
    # The count is read before the runs, so a run started in between moves it.
    with {:ok, now} <- Ash.get(resource, id, opts),
         true <- Approval.current?(now) and now.approval_digest == mission.approval_digest,
         {:ok, runs} <- runs(run_resource, id, opts) do
      account = of(now, runs)

      cond do
        # A start made twice is refused by the key it repeats, not by what the first one holds.
        Enum.any?(runs, &(&1.run_key == run_key)) ->
          {:ok, limits(now)}

        spent = Enum.find(@meters, &match?(%{free: 0}, account[&1])) ->
          {:refused, nothing_left(spent, account[spent])}

        true ->
          case count(now, opts) do
            {:ok, _counted} ->
              {:ok, Map.new(account, fn {meter, %{free: free}} -> {meter, free} end)}

            # By another start, or by a revision or a retirement.
            :moved ->
              draw(mission, run_resource, run_key, opts, attempts - 1)

            {:error, error} ->
              {:error, error}
          end
      end
    else
      false -> {:refused, "the mission is not approved, or its approval no longer holds"}
      {:error, error} -> {:error, error}
    end
  end

  defp runs(run_resource, id, opts),
    do: run_resource |> Ash.Query.filter(mission_id == ^id) |> Ash.read(opts)

  # An update that matched no row wrote nothing, so the start it is part of can go on.
  defp count(mission, opts) do
    case mission
         |> Ash.Changeset.for_update(:count_run, %{}, opts)
         |> Ash.Changeset.filter(
           expr(status == :approved and approval_digest == ^mission.approval_digest)
         )
         |> Ash.update(rollback_on_error?: false) do
      {:ok, counted} -> {:ok, counted}
      {:error, error} -> if stale?(error), do: :moved, else: {:error, error}
    end
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(_error), do: false

  defp limits(mission),
    do: mission |> Approval.envelope() |> Map.take(@meters) |> Map.reject(&is_nil(elem(&1, 1)))

  # A run the mission did not limit when it started may use all of the meter.
  defp holds(run, meter, approved),
    do: max((run.envelope || %{})[meter] || approved, Grant.used(run)[meter])

  defp charged(run, meter) do
    used = Grant.used(run)[meter]
    if call_out?(run), do: max(used, (run.envelope || %{})[meter] || 0), else: used
  end

  # A cancelled run keeps the lease of the worker it was taken from, until the call that
  # worker was in is settled. Past it the worker is taken to be dead, as it is everywhere.
  defp call_out?(%{lease_expires_at: %DateTime{} = at}),
    do: DateTime.after?(at, DateTime.utc_now())

  defp call_out?(_run), do: false

  defp nothing_left(meter, %{approved: approved, spent: spent, held: held}) do
    "the mission has no #{meter} left for another run: #{approved} approved, #{spent} spent, " <>
      "#{held} held by runs that have not ended"
  end
end

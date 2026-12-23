# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Authority do
  @moduledoc """
  What a run may do now under its mission: whether the approval it started under still holds,
  and the write scope that approval bound.

  It is asked where something is about to happen, not once at the start:

    * before each model call (`AshAgent.Run.Stepper`): a run whose mission is no longer
      approved fails as `:denied` with `"mission_not_approved"`, and the step offers the
      model only the tools its scope allows;
    * when a call is requested (`AshAgent.Invocation.Changes.Request`): a call outside the
      scope is `rejected` with `"outside_write_scope"`, before anyone is asked to approve it;
    * when a call is claimed (`AshAgent.Invocation.Changes.Claim`): a row requested before the
      mission was retired or revised becomes `stale`, and its target does not run;
    * when a run delegates (`AshAgent.Delegation`): to an agent the mission admits
      (`admitted_agents/2`), with tools inside the scope.

  A call that is already executing finishes and is recorded.

  The approval holds for a run while the mission is approved, its digest is the one approved
  (`AshAgent.Mission.Approval.current?/1`), and that is the digest the run started under
  (`approval_digest`): a mission revised and approved again on other terms is for another
  run. A child run has no mission of its own. It stands on its root's approval, and is held
  to the scope it was given when it was started.

  A run with no mission has no approval to lose and no scope. One that is not live (`:eval`,
  `:shadow`) stands on the approval like any other, but has no scope: its calls never reach
  a target (`AshAgent.Invocation`). The agents a mission admits (`admitted_agents`) bind a run
  of any mode, because what a person approved is which agents may start, not only what may be
  changed: a dry run of a mission that sets a list is refused an agent outside it, as a live
  run is.
  """

  alias AshAgent.Delegation.Child
  alias AshAgent.Mission.{Admission, Approval, Scope}
  alias AshAgent.Run.Info

  @doc """
  The scope `run` is held to now (nil when none does), or `{:error, :mission_not_approved}`.
  `opts` carry the tenant. Nothing is authorized: the question is the machinery's.
  """
  @spec scope(Ash.Resource.record(), keyword()) ::
          {:ok, Scope.t()} | {:error, :mission_not_approved | term()}
  def scope(run, opts) do
    with {:ok, bounds} <- bounds(run, opts), do: {:ok, bounds.write_scope}
  end

  @doc """
  The agents `run` may delegate to now (`AshAgent.Mission.Admission`): those its root run's
  mission admits, so a child is held to the same list as its root. `{:ok, nil}` when nothing
  bounds them (no mission, or a mission that sets no list), and
  `{:error, :mission_not_approved}` as for `scope/2`. `opts` carry the tenant.
  """
  @spec admitted_agents(Ash.Resource.record(), keyword()) ::
          {:ok, Admission.t()} | {:error, :mission_not_approved | term()}
  def admitted_agents(run, opts) do
    with {:ok, bounds} <- bounds(run, opts), do: {:ok, bounds.admitted_agents}
  end

  @doc """
  Both of what `run` is held to now, from one read of its root and their mission: the scope
  (`scope/2`) and the agents it may delegate to (`admitted_agents/2`). For a caller that asks
  both at once, as `AshAgent.Delegation` does. `{:error, :mission_not_approved}` as for
  `scope/2`. `opts` carry the tenant.
  """
  @spec bounds(Ash.Resource.record(), keyword()) ::
          {:ok, %{write_scope: Scope.t(), admitted_agents: Admission.t()}}
          | {:error, :mission_not_approved | term()}
  def bounds(run, opts) do
    with {:ok, mission} <- resolve(run, opts) do
      {:ok, %{write_scope: write_scope(run, mission), admitted_agents: admitted(mission)}}
    end
  end

  defp write_scope(_run, :none), do: nil
  defp write_scope(%{mode: mode}, _mission) when mode != :live, do: nil

  defp write_scope(run, mission) do
    if Child.child?(run),
      do: (run.delegation || %{})["write_scope"] || %{},
      else: mission.write_scope || %{}
  end

  # `resolve/2` returns a mission only while its approval holds, which it does not over a list
  # with a problem (`Approval.current?/1`): the list normalizes without loss.
  defp admitted(:none), do: nil
  defp admitted(mission), do: Admission.normalize(mission.admitted_agents)

  # The mission the root of `run`'s tree works under, while the approval the root started under
  # holds; `:none` when it works under none.
  defp resolve(run, opts) do
    opts = [tenant: opts[:tenant], authorize?: false, not_found_error?: false]

    with {:ok, %{} = root} <- root(run, opts),
         {:ok, mission} <- mission(root, opts) do
      cond do
        mission == :none -> {:ok, :none}
        holds?(mission, root) -> {:ok, mission}
        true -> {:error, :mission_not_approved}
      end
    else
      {:ok, nil} -> {:error, :mission_not_approved}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Whether `mission`'s approval is the one `run` started under, and still holds."
  @spec holds?(Ash.Resource.record() | nil, Ash.Resource.record()) :: boolean()
  def holds?(nil, _run), do: false

  def holds?(mission, run),
    do: Approval.current?(mission) and mission.approval_digest == run.approval_digest

  defp root(run, opts) do
    if Child.child?(run),
      do: Ash.get(run.__struct__, run.root_run_id, opts),
      else: {:ok, run}
  end

  # A run that started under an approval and names no mission now had it deleted.
  defp mission(%{mission_id: nil, approval_digest: nil}, _opts), do: {:ok, :none}
  defp mission(%{mission_id: nil}, _opts), do: {:ok, nil}
  defp mission(%{mission_id: id} = run, opts), do: Ash.get(Info.mission(run.__struct__), id, opts)
end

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
  a target (`AshAgent.Invocation`).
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
    with {:ok, mission} <- resolve(run, opts) do
      cond do
        mission == :none -> {:ok, nil}
        run.mode != :live -> {:ok, nil}
        Child.child?(run) -> {:ok, (run.delegation || %{})["write_scope"] || %{}}
        true -> {:ok, mission.write_scope || %{}}
      end
    end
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
    case resolve(run, opts) do
      {:ok, :none} -> {:ok, nil}
      {:ok, mission} -> {:ok, Admission.normalize(mission.admitted_agents)}
      {:error, error} -> {:error, error}
    end
  end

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

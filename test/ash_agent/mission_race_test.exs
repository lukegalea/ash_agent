# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionRaceTest do
  @moduledoc """
  A person changes a mission while its work is being claimed, on a host where every write
  takes one lock (`AshAgent.Test.Audited`): the claim reads the mission, then waits for the
  lock the change holds.
  """
  use AshAgent.CommittedCase, async: false

  alias AshAgent.Invocation.Executor
  alias AshAgent.Mission.Approval
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Audited, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{CredentialCheck, Invocation, Run}

  @agent "clinic.check_reader"
  @record "AshAgent.Test.CredentialCheck.record"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp approved!(version, nurse, attrs \\ %{}) do
    %{
      goal_item: "SYNTHETIC-ITEM-1",
      criteria: [%{"id" => "AC-1", "wording" => "SYNTHETIC"}],
      criteria_lock: "lock-1",
      agent_key: @agent,
      agent_version_id: version.id,
      write_scope: %{"actions" => [@record]}
    }
    |> Map.merge(attrs)
    |> Domain.define_mission!(actor: %{id: "author"})
    |> approve!(nurse)
  end

  defp approve!(mission, nurse),
    do: Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)

  test "a start that waited behind a smaller envelope does not get the larger one", %{
    nurse: nurse,
    version: version
  } do
    mission = approved!(version, nurse, %{max_output_tokens: 1000})
    Audited.on()

    revise = fn ->
      Repo.transaction(fn ->
        mission
        |> Domain.revise_mission!(%{max_output_tokens: 8}, actor: nurse)
        |> approve!(nurse)
      end)
    end

    start = fn -> Domain.start_run(@agent, "S", %{mission_id: mission.id}, actor: nurse) end

    assert [{:ok, _approved}, {:error, error}] = in_turn([revise, start])
    assert Exception.message(error) =~ "approval no longer holds"
    assert Ash.read!(Run) == []
  end

  test "a claim that waited behind the change does not run the call", %{
    nurse: nurse,
    version: version
  } do
    args = %{"input" => %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC"}}
    ScriptedModel.script!([{:tools, [{"w1", "credential_check_record", args}]}])
    mission = approved!(version, nurse)
    run = Domain.start_run!(@agent, "SYNTHETIC", %{mission_id: mission.id}, actor: nurse)
    {:ok, :waiting} = Stepper.step(Run, run.id, machinery())
    [call] = Ash.read!(Invocation)

    Audited.on()

    assert [%{status: :retired}, {:ok, :stale}] =
             in_turn([
               fn -> Domain.retire_mission!(mission, actor: nurse) end,
               fn -> Executor.execute(Invocation, call.id, machinery()) end
             ])

    assert Ash.read!(CredentialCheck, authorize?: false) == []
    assert %{status: :stale, error_code: "mission_not_approved"} = Domain.get_invocation!(call.id)
  end
end

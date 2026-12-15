# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionBindingTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  alias AshAgent.Mission.Approval
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Run

  @agent "clinic.check_reader"

  @strict %{
    "id" => "AC-1",
    "version" => 1,
    "wording" => "SYNTHETIC: the answer says nothing is missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]
  }

  @lax %{
    "id" => "AC-1",
    "version" => 2,
    "wording" => "SYNTHETIC: the answer says three are missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => 3}}]
  }

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_done_condition)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp mission!(attrs \\ %{}) do
    version =
      CheckReader
      |> Domain.register_agent!()
      |> Domain.publish_agent_version!(%{})

    Domain.define_mission!(
      Map.merge(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: [@strict],
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id
        },
        attrs
      ),
      actor: %{id: "author"}
    )
  end

  defp approved!(mission, person),
    do: Domain.approve_mission!(mission, Approval.digest(mission), actor: person)

  defp start!(mission, nurse),
    do:
      Domain.start_run!(@agent, "SYNTHETIC: check RN-1", %{mission_id: mission.id}, actor: nurse)

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  test "criteria revised after the run started, and not approved again, do not decide it",
       %{nurse: nurse} do
    mission = mission!() |> approved!(nurse)
    run = start!(mission, nurse)

    # The goal is revised while the model answers: the approval no longer holds.
    revise = fn ->
      revision = %{criteria: [@lax], criteria_lock: "lock-2"}
      refute mission |> Domain.revise_mission!(revision, actor: nurse) |> Approval.current?()
    end

    ScriptedModel.script!([{:during, revise, {:text, ~s({"missing": 3})}}])

    assert {:ok, :waiting} = step(run)

    assert %{status: :waiting, blocked_on: :review, verdict: %{"verdict" => "insufficient"}} =
             reload(run)
  end

  test "the done-condition sees the run with the model call that gave the answer counted",
       %{nurse: nurse} do
    test = self()

    Application.put_env(:ash_agent, :test_done_condition,
      evidence: fn run ->
        send(test, {:seen, run.step_count})
        {:ok, %{run_id: run.id, answer: %{"missing" => 0}}}
      end
    )

    ScriptedModel.script!([{:text, ~s({"missing": 0})}])
    run = mission!() |> approved!(nurse) |> start!(nurse)

    assert {:ok, :completed} = step(run)
    assert_received {:seen, 1}
    assert reload(run).step_count == 1
  end
end

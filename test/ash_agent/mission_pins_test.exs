# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionPinsTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  alias AshAgent.Mission.{Approval, Pins}
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Run

  @agent "clinic.check_reader"

  @pins %{code_revision: "abc123", policy_version: "p-7", evaluator_suite: "suite-3"}

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      AshAgent.Test.Pins.restore()
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp mission! do
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})

    Domain.define_mission!(
      %{
        goal_item: "SYNTHETIC-ITEM-1",
        goal_version: 1,
        criteria: [%{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC: it is answered."}],
        criteria_lock: "lock-1",
        agent_key: @agent,
        agent_version_id: version.id
      },
      actor: %{id: "author"}
    )
  end

  defp approve!(mission, person),
    do: Domain.approve_mission!(mission, Approval.shown_digest(mission), actor: person)

  test "approve records what the host's behaviour answers", %{nurse: nurse} do
    AshAgent.Test.Pins.set(@pins)
    mission = mission!()
    assert %{code_revision: nil, policy_version: nil, evaluator_suite: nil} = mission

    approved = approve!(mission, nurse)

    assert %{code_revision: "abc123", policy_version: "p-7", evaluator_suite: "suite-3"} =
             approved

    assert Approval.current?(approved)
    assert approved.approval_digest == Approval.shown_digest(mission)
    assert Approval.bound(approved)["pins"]["code_revision"] == "abc123"
  end

  test "a person is refused when the pins moved after they were shown the digest", %{nurse: nurse} do
    AshAgent.Test.Pins.set(@pins)
    mission = mission!()
    shown = Approval.shown_digest(mission)

    AshAgent.Test.Pins.set(%{@pins | code_revision: "def456"})

    assert {:error, error} = Domain.approve_mission(mission, shown, actor: nurse)
    assert Exception.message(error) =~ "changed since it was shown"
  end

  test "the digest changes when one of them changes" do
    base = struct(mission!(), @pins)

    for {key, value} <- [code_revision: "x", policy_version: "x", evaluator_suite: "x"] do
      refute Approval.digest(struct(base, [{key, value}])) == Approval.digest(base)
    end
  end

  test "a host with no pins answers nil, records nil and keeps the digest it had", %{nurse: nurse} do
    mission = mission!()

    assert Pins.current(mission) == %{
             code_revision: nil,
             policy_version: nil,
             evaluator_suite: nil
           }

    refute Map.has_key?(Approval.bound(mission), "pins")

    approved = approve!(mission, nurse)
    assert %{code_revision: nil, policy_version: nil, evaluator_suite: nil} = approved
    assert Approval.current?(approved)
  end

  test "a partial answer records the keys it has", %{nurse: nurse} do
    AshAgent.Test.Pins.set(%{code_revision: "abc123"})
    approved = approve!(mission!(), nurse)
    assert %{code_revision: "abc123", policy_version: nil, evaluator_suite: nil} = approved
    assert Approval.current?(approved)
  end

  test "a run is refused when its mission's pins moved after approval", %{nurse: nurse} do
    AshAgent.Test.Pins.set(@pins)
    approved = approve!(mission!(), nurse)

    run =
      Domain.start_run!(@agent, "SYNTHETIC: check RN-1", %{mission_id: approved.id}, actor: nurse)

    AshAgent.Test.Pins.set(%{@pins | policy_version: "p-8"})

    refute Approval.current?(approved)

    assert {:error, error} =
             Domain.start_run(@agent, "SYNTHETIC", %{mission_id: approved.id}, actor: nurse)

    assert Exception.message(error) =~ "not approved"

    assert {:ok, :failed} = Stepper.step(Run, run.id, actor: %{id: "machinery"})
    assert %{failure_class: :denied, error_code: "mission_not_approved"} = Domain.get_run!(run.id)
  end

  test "revising what the approval bound clears the recorded pins", %{nurse: nurse} do
    AshAgent.Test.Pins.set(@pins)
    approved = approve!(mission!(), nurse)

    revised = Domain.revise_mission!(approved, %{max_tool_calls: 9}, actor: nurse)

    assert %{status: :draft, code_revision: nil, policy_version: nil, evaluator_suite: nil} =
             revised
  end
end

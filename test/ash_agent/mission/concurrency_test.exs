# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.ConcurrencyTest do
  @moduledoc "Starts of one mission at once, on connections of their own, in transactions that commit."

  use AshAgent.CommittedCase, async: false

  alias AshAgent.Mission.Approval

  alias AshAgent.Test.{
    Agents.CheckReader,
    Audited,
    Domain,
    ExecutionIdentity,
    Mission,
    Run,
    ScriptedModel
  }

  @agent "clinic.check_reader"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp mission!(version, nurse, envelope) do
    mission =
      %{
        goal_item: "SYNTHETIC-ITEM-1",
        criteria: [%{"id" => "AC-1", "wording" => "SYNTHETIC"}],
        criteria_lock: "lock-1",
        agent_key: @agent,
        agent_version_id: version.id
      }
      |> Map.merge(envelope)
      |> Domain.define_mission!(actor: %{id: "author"})

    Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
  end

  defp start(mission, nurse),
    do: Domain.start_run(@agent, "SYNTHETIC", %{mission_id: mission.id}, actor: nurse)

  for audit? <- [false, true] do
    test "of runs started at once one is given the envelope (audit lock: #{audit?})", %{
      nurse: nurse,
      version: version
    } do
      if unquote(audit?), do: Audited.on()

      for _round <- 1..5 do
        mission = mission!(version, nurse, %{max_output_tokens: 100})
        outcomes = at_once(for _ <- 1..6, do: fn -> start(mission, nurse) end)

        assert [{:ok, run}] = Enum.filter(outcomes, &match?({:ok, _}, &1))
        assert run.envelope == %{"output_tokens" => 100}

        for {:error, error} <- outcomes, do: assert(Exception.message(error) =~ "100 held")

        assert Ash.get!(Mission, mission.id).runs_started == 1
        assert Enum.count(Ash.read!(Run), &(&1.mission_id == mission.id)) == 1
      end
    end
  end

  test "with no meters they all start", %{nurse: nurse, version: version} do
    mission = mission!(version, nurse, %{})
    outcomes = at_once(for _ <- 1..4, do: fn -> start(mission, nurse) end)
    assert Enum.all?(outcomes, &match?({:ok, _}, &1))
  end
end

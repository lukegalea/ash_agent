# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.AdmissionTest do
  @moduledoc """
  A run under a mission delegates only to the agents its root's mission admits
  (`admitted_agents`), and a pinned one only at its pin. A mission that sets no list, and a run
  with no mission, delegate as before.
  """

  # Serial: the scripted model is one named process, and the test execution identity's start
  # grants are held in a persistent term.
  use AshAgent.DataCase, async: false

  import AshAgent.Test.Delegating.Helpers
  import AshAgent.Test.Refusal

  alias AshAgent.Mission.Approval
  alias AshAgent.Test.{Domain, ExecutionIdentity, ScriptedModel}

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    %{nurse: clinic!()}
  end

  defp under_mission!(nurse, admitted) do
    version = Domain.latest_published_agent_version!("clinic.lead")

    mission =
      Domain.define_mission!(
        %{
          goal_item: "SYNTHETIC-1",
          goal_version: 1,
          criteria: [%{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC"}],
          criteria_lock: "lock-1",
          agent_key: "clinic.lead",
          agent_version_id: version.id,
          write_scope: %{},
          admitted_agents: admitted
        },
        actor: %{id: "author"}
      )

    mission = Domain.approve_mission!(mission, Approval.digest(mission), actor: %{id: "boss"})
    lead!(nurse, %{mission_id: mission.id})
  end

  defp version_id(agent), do: Domain.latest_published_agent_version!(agent).id

  # Refused with a fixed code and a reason the model reads, and nothing started.
  defp assert_refused(run, input, message) do
    call = asked!(run, input)
    assert {call.status, call.failure_class} == {:failed, :business}
    assert call.error_code == "delegation_refused"
    assert why(call) =~ message
    assert children(run) == []
    assert reload(run).delegated == %{}
  end

  defp to_reader(tools),
    do: %{"agent" => "clinic.reader", "variables" => %{"ward" => "A"}, "tools" => tools}

  describe "a mission that admits a list" do
    test "starts an agent it names, at any version when it pins none", %{nurse: nurse} do
      run = under_mission!(nurse, [%{"key" => "clinic.helper"}])
      assert asked!(run, %{}).status == :dispatched
      assert child(run).agent_key == "clinic.helper"
    end

    test "refuses an agent outside the list", %{nurse: nurse} do
      run = under_mission!(nurse, [%{"key" => "clinic.reader"}])

      assert_refused(run, %{}, "clinic.helper is outside the agents this mission admits")
    end

    test "starts a pinned agent at its pin, and refuses it at any other version", %{nurse: nurse} do
      pinned = [%{"key" => "clinic.helper", "version_id" => version_id("clinic.helper")}]
      assert asked!(under_mission!(nurse, pinned), %{}).status == :dispatched

      elsewhere = [%{"key" => "clinic.helper", "version_id" => Ash.UUID.generate()}]

      assert_refused(
        under_mission!(nurse, elsewhere),
        %{},
        "this mission admits clinic.helper only at the version it pins"
      )
    end

    test "an empty list refuses every delegation", %{nurse: nurse} do
      run = under_mission!(nurse, [])

      assert_refused(run, %{}, "this mission admits no agent to delegate to")
    end

    test "binds a child that delegates again to its root's list", %{nurse: nurse} do
      # The coordinator is admitted, the reader below it is not.
      run = under_mission!(nurse, [%{"key" => "clinic.coordinator"}])

      ScriptedModel.script!([
        {:tools,
         [
           delegate("d1", %{
             "agent" => "clinic.coordinator",
             "tools" => ["checks_in_run", "delegate"]
           })
         ]}
      ])

      {_call, coordinator} = delegated!(run)
      assert coordinator.mission_id == nil

      assert_refused(
        coordinator,
        to_reader(["checks_in_run"]),
        "clinic.reader is outside the agents this mission admits"
      )

      # The control: with the reader admitted too, the same grandchild starts.
      run =
        under_mission!(nurse, [%{"key" => "clinic.coordinator"}, %{"key" => "clinic.reader"}])

      ScriptedModel.script!([
        {:tools,
         [
           delegate("d1", %{
             "agent" => "clinic.coordinator",
             "tools" => ["checks_in_run", "delegate"]
           })
         ]}
      ])

      {_call, coordinator} = delegated!(run)
      assert asked!(coordinator, to_reader(["checks_in_run"])).status == :dispatched
      assert child(coordinator).root_run_id == run.id
    end
  end

  describe "nothing bounds the agents" do
    test "of a mission that sets no list: any published agent starts", %{nurse: nurse} do
      run = under_mission!(nurse, nil)
      assert asked!(run, %{}).status == :dispatched

      run = under_mission!(nurse, nil)
      assert asked!(run, to_reader(["checks_in_run"])).status == :dispatched
    end

    test "of a run with no mission", %{nurse: nurse} do
      run = lead!(nurse)
      assert run.mission_id == nil
      assert asked!(run, %{}).status == :dispatched
      assert child(run).agent_key == "clinic.helper"
    end
  end
end

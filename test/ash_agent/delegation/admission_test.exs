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

  alias AshAgent.AgentVersion.Actions.RegisterFromCode
  alias AshAgent.Mission.Approval
  alias AshAgent.Test.{AgentVersion, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Delegating.Agents.Helper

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

  # A later version of the helper with other instructions, as a host that edits it would publish.
  defp publish_helper!(instructions) do
    content =
      Helper.__agent__()
      |> AshAgent.Agent.content()
      |> Map.merge(%{instructions: instructions, source: :code})

    {:ok, draft} = RegisterFromCode.register(AgentVersion, content, authorize?: false)
    Domain.publish_agent_version!(draft, %{})
  end

  # The queries of `fun` that read the missions table.
  defp count_mission_reads(fun) do
    test = self()
    handler = "mission-reads-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ash_agent, :test, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if metadata.source == "agent_missions" and String.starts_with?(metadata.query, "SELECT"),
          do: send(test, {:mission_read, handler})
      end,
      nil
    )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    count_messages({:mission_read, handler}, 0)
  end

  defp count_messages(message, count) do
    receive do
      ^message -> count_messages(message, count + 1)
    after
      0 -> count
    end
  end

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

    test "an entry without a pin admits a version published after the approval", %{
      nurse: nurse
    } do
      first = version_id("clinic.helper")
      unpinned = under_mission!(nurse, [%{"key" => "clinic.helper"}])
      pinned = under_mission!(nurse, [%{"key" => "clinic.helper", "version_id" => first}])

      later = publish_helper!("Do the one task you are given, and nothing more.")
      refute later.id == first

      # The approval named the key, not the instructions: the new version starts.
      assert asked!(unpinned, %{}).status == :dispatched
      assert child(unpinned).agent_version_id == later.id

      # A pin holds the approval to the version it names.
      assert_refused(pinned, %{}, "this mission admits clinic.helper only at the version it pins")
    end

    test "delegating reads the root's mission once", %{nurse: nurse} do
      run = under_mission!(nurse, [%{"key" => "clinic.helper"}])
      ScriptedModel.script!([{:tools, [delegate("d1", %{})]}])
      {:ok, :waiting} = step(run)
      [call] = calls(run)

      reads = count_mission_reads(fn -> {:ok, :dispatched} = execute(call) end)

      # One read is the claim's (`AshAgent.Invocation.Changes.Claim`), one the delegation's.
      assert child(run).agent_key == "clinic.helper"
      assert reads == 2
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

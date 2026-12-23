# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionAdmissionTest do
  @moduledoc """
  A mission's `admitted_agents`: set when it is defined, part of what a person approves, and
  answered by a pure function a host asks before offering an agent to delegate to.
  """

  # Serial: the scripted model is one named process, and the test execution identity's start
  # grants are held in a persistent term.
  use AshAgent.DataCase, async: false

  alias AshAgent.Mission.{Admission, Approval}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}

  doctest AshAgent.Mission

  @agent "clinic.check_reader"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)

    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp attrs(version, extra) do
    Map.merge(
      %{
        goal_item: "SYNTHETIC-ITEM-1",
        goal_version: 1,
        criteria: [%{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC"}],
        criteria_lock: "lock-1",
        agent_key: @agent,
        agent_version_id: version.id
      },
      extra
    )
  end

  defp mission!(version, extra \\ %{}),
    do: Domain.define_mission!(attrs(version, extra), actor: %{id: "author"})

  defp approved!(mission, person),
    do: Domain.approve_mission!(mission, Approval.digest(mission), actor: person)

  describe "define" do
    test "keeps the list in one form: string keys, a pin only where one is given, by key", %{
      version: version
    } do
      pin = Ash.UUID.generate()

      mission =
        mission!(version, %{
          admitted_agents: [
            %{key: "clinic.reader", version_id: String.upcase(pin)},
            %{"key" => "clinic.coder", "version_id" => nil}
          ]
        })

      assert mission.admitted_agents == [
               %{"key" => "clinic.coder"},
               %{"key" => "clinic.reader", "version_id" => pin}
             ]

      assert Domain.get_mission!(mission.id).admitted_agents == mission.admitted_agents
    end

    test "leaves a mission that sets no list with none, and an empty list empty", %{
      version: version
    } do
      assert mission!(version).admitted_agents == nil
      assert mission!(version, %{admitted_agents: []}).admitted_agents == []
    end

    test "refuses a list a person could not approve", %{version: version} do
      for {admitted, message} <- [
            {[%{"version_id" => Ash.UUID.generate()}], "must be an agent key"},
            {[%{"key" => ""}], "must be an agent key"},
            {[%{"key" => "clinic.reader", "version_id" => "v3"}], "the id of an agent version"},
            {[%{"key" => "clinic.reader", "role" => "coder"}], ~s(holds "role")},
            {[%{"key" => "clinic.reader"}, %{"key" => "clinic.reader", "version_id" => nil}],
             "names clinic.reader twice"}
          ] do
        assert {:error, error} =
                 Domain.define_mission(attrs(version, %{admitted_agents: admitted}),
                   actor: %{id: "author"}
                 )

        assert Exception.message(error) =~ message
      end
    end
  end

  describe "the approval" do
    test "binds the list, and a mission that sets none keeps the digest it had", %{
      nurse: nurse,
      version: version
    } do
      unbounded = mission!(version)
      refute Map.has_key?(Approval.bound(unbounded), "admitted_agents")

      empty = mission!(version, %{admitted_agents: []})
      assert Approval.bound(empty)["admitted_agents"] == []
      refute Approval.digest(empty) == Approval.digest(unbounded)

      approved =
        approved!(mission!(version, %{admitted_agents: [%{"key" => "clinic.reader"}]}), nurse)

      assert Approval.current?(approved)
      assert Approval.bound(approved)["admitted_agents"] == [%{"key" => "clinic.reader"}]

      # The fragment has no action that changes the list; this stands in for a host action that
      # would, after which the approval must no longer hold.
      for admitted <- [
            nil,
            [],
            [%{"key" => "clinic.reader"}, %{"key" => "clinic.coder"}],
            [%{"key" => "clinic.reader", "version_id" => Ash.UUID.generate()}]
          ] do
        refute Approval.current?(struct(approved, admitted_agents: admitted)),
               "still current with #{inspect(admitted)}"
      end
    end

    test "written behind the package's back, the list stops the mission's runs", %{
      nurse: nurse,
      version: version
    } do
      approved =
        approved!(mission!(version, %{admitted_agents: [%{"key" => "clinic.reader"}]}), nurse)

      Ash.Seed.update!(approved, %{
        admitted_agents: [%{"key" => "clinic.reader"}, %{"key" => "clinic.coder"}]
      })

      reread = Domain.get_mission!(approved.id)
      refute Approval.current?(reread)

      assert {:error, error} =
               Domain.start_run(@agent, "SYNTHETIC", %{mission_id: reread.id}, actor: nurse)

      assert Exception.message(error) =~ "not approved"
    end

    test "no longer holds once the list is written to one no one could approve", %{
      nurse: nurse,
      version: version
    } do
      approved =
        approved!(mission!(version, %{admitted_agents: [%{"key" => "clinic.reader"}]}), nurse)

      # Each of these reads, once its problem is dropped, as the list that was approved: the
      # approval must not hold over a list it would refuse.
      for admitted <- [
            [%{"key" => "clinic.reader", "version_id" => "v3"}],
            [%{"key" => "clinic.reader", "role" => "coder"}]
          ] do
        Ash.Seed.update!(approved, %{admitted_agents: admitted})
        refute Approval.current?(Domain.get_mission!(approved.id)), inspect(admitted)
      end
    end

    test "is refused for a list that holds what no one could approve", %{
      nurse: nurse,
      version: version
    } do
      bad =
        version
        |> mission!()
        |> Ash.Seed.update!(%{
          admitted_agents: [%{"key" => "clinic.reader", "version_id" => "v3"}]
        })

      assert {:error, error} = Domain.approve_mission(bad, Approval.digest(bad), actor: nurse)

      assert Exception.message(error) =~ "the id of an agent version"
    end
  end

  test "revise does not take the list: a mission that needs another is a new mission", %{
    nurse: nurse,
    version: version
  } do
    approved =
      approved!(mission!(version, %{admitted_agents: [%{"key" => "clinic.reader"}]}), nurse)

    assert {:error, error} =
             Domain.revise_mission(approved, %{admitted_agents: []}, actor: nurse)

    assert Exception.message(error) =~ "admitted_agents"
    assert Approval.current?(Domain.get_mission!(approved.id))
  end

  describe "admits?/3" do
    test "nil admits any agent at any version; a run with no mission is open to any" do
      assert AshAgent.Mission.admits?(
               %{admitted_agents: nil},
               "clinic.coder",
               Ash.UUID.generate()
             )

      assert AshAgent.Mission.admits?(nil, "clinic.coder", nil)
    end

    test "a list admits the keys it names, a pinned key at its pin alone" do
      pin = Ash.UUID.generate()

      mission = %{
        admitted_agents: [
          %{"key" => "clinic.reader"},
          %{"key" => "clinic.coder", "version_id" => pin}
        ]
      }

      assert AshAgent.Mission.admits?(mission, "clinic.reader", Ash.UUID.generate())
      assert AshAgent.Mission.admits?(mission, "clinic.coder", pin)
      refute AshAgent.Mission.admits?(mission, "clinic.coder", Ash.UUID.generate())
      refute AshAgent.Mission.admits?(mission, "clinic.coder", nil)
      refute AshAgent.Mission.admits?(mission, "clinic.verifier", nil)
    end

    test "a list no one could approve admits nothing" do
      pin = Ash.UUID.generate()

      for admitted <- [
            [%{"key" => "clinic.reader", "version_id" => "v3"}],
            [%{"key" => "clinic.reader"}, "clinic.coder"],
            [%{"key" => "clinic.reader", "role" => "coder"}],
            [%{"key" => "clinic.reader"}, %{"key" => "clinic.reader", "version_id" => pin}]
          ] do
        refute AshAgent.Mission.admits?(%{admitted_agents: admitted}, "clinic.reader", pin),
               inspect(admitted)

        refute Admission.admits?(admitted, "clinic.reader", nil), inspect(admitted)
        assert Admission.entry(admitted, "clinic.reader") == nil, inspect(admitted)
      end
    end

    test "an empty list admits nothing" do
      refute AshAgent.Mission.admits?(%{admitted_agents: []}, "clinic.reader", nil)
      refute Admission.admits?([], "clinic.reader", nil)
    end
  end
end

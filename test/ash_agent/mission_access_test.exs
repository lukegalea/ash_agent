# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionAccessTest do
  @moduledoc """
  A mission is never approved to change who may do what, and a migration always asks a
  person.
  """
  use AshAgent.DataCase, async: false

  alias AshAgent.Invocation.Target
  alias AshAgent.Mission.{Approval, Scope}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}

  @agent "clinic.check_reader"
  @record "AshAgent.Test.CredentialCheck.record"
  @grant "AshAgent.Test.CredentialCheck.grant_access"
  @migrate "AshAgent.Test.CredentialCheck.rebuild_index"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp attrs(version, scope) do
    %{
      goal_item: "SYNTHETIC-ITEM-1",
      goal_version: 1,
      criteria: [%{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC: judged."}],
      criteria_lock: "lock-1",
      agent_key: @agent,
      agent_version_id: version.id,
      write_scope: scope
    }
  end

  defp request!(run, nurse, name, args) do
    parent = %{run_id: run.id, step_seq: 1, tool_call_id: "by-hand"}
    key = "test:#{System.unique_integer([:positive])}"
    Domain.invoke!(name, args, %{key: key, parent: parent}, actor: nurse)
  end

  test "a scope naming a grant-changing action is refused at define and at approve",
       %{nurse: nurse, version: version} do
    assert {:error, error} =
             Domain.define_mission(attrs(version, %{"actions" => [@grant]}), actor: %{id: "a"})

    assert Exception.message(error) =~ "changes who may do what"

    # A row written before the declaration existed is refused at approve too.
    seeded = Ash.Seed.seed!(AshAgent.Test.Mission, attrs(version, %{"actions" => [@grant]}))

    assert {:error, error} =
             Domain.approve_mission(seeded, Approval.digest(seeded), actor: nurse)

    assert Exception.message(error) =~ "changes who may do what"
  end

  test "a scope written before the flag is held: no run starts, and a call is outside it",
       %{nurse: nurse, version: version} do
    # Control: the same scope without the access change runs.
    ok = Domain.define_mission!(attrs(version, %{"actions" => [@record]}), actor: %{id: "a"})
    ok = Domain.approve_mission!(ok, Approval.digest(ok), actor: nurse)
    run = Domain.start_run!(@agent, "SYNTHETIC", %{mission_id: ok.id}, actor: nurse)

    assert %{status: :ready} =
             request!(run, nurse, @record, %{"licence_number" => "RN-1", "clinician_name" => "S"})

    # A scope written before the flag existed, approved as it stood: no run starts under it,
    # and a call that reached the scope check would still be outside it.
    old = Ash.Seed.seed!(AshAgent.Test.Mission, attrs(version, %{"actions" => [@grant]}))
    digest = Approval.digest(old)

    old =
      Ash.Seed.update!(old, %{
        status: :approved,
        approval_digest: digest,
        approved_at: DateTime.utc_now()
      })

    assert Approval.current?(old)

    assert {:error, error} =
             Domain.start_run(@agent, "SYNTHETIC", %{mission_id: old.id}, actor: nurse)

    assert Exception.message(error) =~ "changes who may do what"

    {:ok, target} = Target.resolve(@grant)
    refute Scope.allows?(old.write_scope, AshAgent.Test.Run, target)
    {:ok, recordable} = Target.resolve(@record)
    assert Scope.allows?(%{"actions" => [@record]}, AshAgent.Test.Run, recordable)
  end

  test "a migration call under a mission asks a person", %{nurse: nurse, version: version} do
    mission =
      Domain.define_mission!(attrs(version, %{"actions" => [@migrate]}), actor: %{id: "a"})

    mission = Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
    run = Domain.start_run!(@agent, "SYNTHETIC", %{mission_id: mission.id}, actor: nurse)

    row = request!(run, nurse, @migrate, %{"licence_number" => "RN-1"})
    assert row.status == :awaiting_approval
    assert Scope.migrations(mission.write_scope) == [@migrate]
    assert Scope.migrations(%{"actions" => [@record]}) == []
  end
end

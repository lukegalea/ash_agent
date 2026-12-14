# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionAuthorityTest do
  @moduledoc """
  A run does no more than its mission's approval says, for as long as the approval holds: the
  write scope, the approval itself, and terms nothing enforces. Each refusal has a control
  beside it, the same work inside what was approved, which runs.

  The tests look at what happened (records written, model calls made), not at which step of
  the engine said no.
  """
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Mission.{Approval, Scope}
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{Audited, Board, CredentialCheck, Invocation, Run}

  @agent "clinic.check_reader"
  @record "AshAgent.Test.CredentialCheck.record"
  @other "AshAgent.Test.CredentialCheck.notify_board"
  @final [:succeeded, :failed, :rejected, :stale, :cancelled]

  @criterion %{
    "id" => "AC-1",
    "version" => 1,
    "wording" => "SYNTHETIC: the answer says nothing is missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]
  }

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_done_condition)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)

    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp define(version, attrs) do
    Domain.define_mission(
      Map.merge(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: [@criterion],
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id,
          write_scope: %{"actions" => [@record]}
        },
        attrs
      ),
      actor: %{id: "author"}
    )
  end

  defp approved!(version, nurse, attrs \\ %{}) do
    {:ok, mission} = define(version, attrs)
    Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
  end

  defp start(mission, nurse, extra),
    do:
      Domain.start_run(
        @agent,
        "SYNTHETIC: check RN-1",
        Map.merge(%{mission_id: mission.id}, extra),
        actor: nurse
      )

  defp start!(mission, nurse, extra \\ %{}) do
    {:ok, run} = start(mission, nurse, extra)
    run
  end

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)
  defp reread(mission), do: Ash.reload!(mission, authorize?: false)

  defp steps(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp calls(run),
    do:
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(invocation_key: :asc)
      |> Ash.read!()

  defp execute_open!(run) do
    for %{status: status} = row <- calls(run), status not in @final do
      {:ok, _outcome} = Executor.execute(Invocation, row.id, machinery())
    end

    :ok
  end

  defp checks, do: Ash.read!(CredentialCheck, authorize?: false)

  defp record_call(id),
    do:
      {id, "credential_check_record",
       %{"input" => %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}}}

  defp request!(run, nurse) do
    parent = %{run_id: run.id, step_seq: 1, tool_call_id: "by-hand"}
    key = "test:#{System.unique_integer([:positive])}"
    args = %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC"}
    Domain.invoke!(@record, args, %{key: key, parent: parent}, actor: nurse)
  end

  defp script_record!,
    do: ScriptedModel.script!([{:tools, [record_call("w1")]}, {:text, ~s({"missing": 0})}])

  describe "the write scope" do
    test "an action the mission names runs", %{nurse: nurse, version: version} do
      script_record!()
      run = version |> approved!(nurse) |> start!(nurse)

      {:ok, _} = step(run)
      execute_open!(run)
      assert [%{licence_number: "RN-1"}] = checks()
    end

    for {what, scope} <- [
          {"another action", %{"actions" => [@other]}},
          {"no action", %{"actions" => []}},
          {"nothing", %{}}
        ] do
      test "a mission whose scope names #{what} writes nothing", %{nurse: nurse, version: version} do
        script_record!()

        run =
          version
          |> approved!(nurse, %{write_scope: unquote(Macro.escape(scope))})
          |> start!(nurse)

        {:ok, _} = step(run)
        execute_open!(run)
        assert checks() == []
      end
    end

    test "the model is offered what it may use, and nothing else", %{
      nurse: nurse,
      version: version
    } do
      offered = fn scope ->
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> approved!(nurse, %{write_scope: scope}) |> start!(nurse)
        {:ok, :completed} = step(run)
        [%{tools: tools}] = ScriptedModel.requests()
        tools
      end

      assert "credential_check_record" in offered.(%{"actions" => [@record]})
      refute "credential_check_notify_board" in offered.(%{"actions" => [@record]})
      refute "credential_check_record" in offered.(%{})
      assert "checks_in_run" in offered.(%{})
    end

    test "a call requested for the run any other way is refused too, and says why", %{
      nurse: nurse,
      version: version
    } do
      mission = approved!(version, nurse, %{write_scope: %{"actions" => [@record]}})
      assert mission |> start!(nurse) |> request!(nurse) |> Map.get(:status) == :ready

      mission = approved!(version, nurse, %{write_scope: %{"actions" => [@other]}})
      row = mission |> start!(nurse) |> request!(nurse)
      assert {row.status, row.error_code} == {:rejected, "outside_write_scope"}
      assert [%{"message" => message}] = row.rejection_details["errors"]
      assert message =~ "outside the write scope"
    end

    test "reading needs no scope", %{nurse: nurse, version: version} do
      ScriptedModel.script!([
        {:tools, [{"r1", "checks_in_run", %{"input" => %{}}}]},
        {:text, ~s({"missing": 0})}
      ])

      run = version |> approved!(nurse, %{write_scope: %{}}) |> start!(nurse)
      assert {:ok, :queued} = step(run)
      assert {:ok, _} = step(run)
      assert [_first, second] = ScriptedModel.requests()
      refute inspect(second.messages) =~ "not offered"
    end

    test "an eval run is not held to it: its targets never run", %{nurse: nurse, version: version} do
      script_record!()

      run =
        version
        |> approved!(nurse, %{write_scope: %{}})
        |> start!(nurse, %{mode: :eval, fixtures: %{@record => %{"id" => "SYNTHETIC"}}})

      {:ok, :waiting} = step(run)
      execute_open!(run)
      assert [%{status: :succeeded}] = calls(run)
      assert checks() == []
    end
  end

  describe "the approval" do
    setup %{nurse: nurse, version: version} do
      script_record!()
      mission = approved!(version, nurse)
      run = start!(mission, nurse)
      {:ok, :waiting} = step(run)
      [%{status: :ready} = call] = calls(run)
      %{mission: mission, run: run, call: call}
    end

    test "still holds when the call is claimed: it runs", %{call: call} do
      assert {:ok, :succeeded} = Executor.execute(Invocation, call.id, machinery())
      assert [_] = checks()
    end

    test "retired after the call was asked for: it does not run", %{
      mission: mission,
      call: call,
      nurse: nurse
    } do
      Domain.retire_mission!(mission, actor: nurse)
      assert {:ok, :stale} = Executor.execute(Invocation, call.id, machinery())
      assert Domain.get_invocation!(call.id).error_code == "mission_not_approved"
      assert checks() == []
    end

    test "retired: the run stops before its next model call, and asks for nothing more", %{
      mission: mission,
      run: run,
      call: call,
      nurse: nurse
    } do
      Domain.retire_mission!(mission, actor: nurse)
      {:ok, :stale} = Executor.execute(Invocation, call.id, machinery())
      assert {:ok, :failed} = step(run)
      assert %{failure_class: :denied, error_code: "mission_not_approved"} = reload(run)
      assert length(ScriptedModel.requests()) == 1

      assert %{status: :rejected, error_code: "mission_not_approved"} = request!(run, nurse)
    end

    test "revised and approved again: that is another goal, not this run's", %{
      mission: mission,
      run: run,
      call: call,
      nurse: nurse
    } do
      revised = Domain.revise_mission!(mission, %{criteria_lock: "lock-2"}, actor: nurse)
      again = Domain.approve_mission!(revised, Approval.digest(revised), actor: nurse)
      assert Approval.current?(again)

      assert {:ok, :stale} = Executor.execute(Invocation, call.id, machinery())
      assert {:ok, :failed} = step(run)
      assert checks() == []
    end

    test "revised and approved again with other terms: they are for another run", %{
      mission: mission,
      run: run,
      call: call,
      nurse: nurse
    } do
      revised = Domain.revise_mission!(mission, %{max_output_tokens: 8}, actor: nurse)
      again = Domain.approve_mission!(revised, Approval.digest(revised), actor: nurse)
      assert again.criteria_lock == run.criteria_lock

      assert {:ok, :stale} = Executor.execute(Invocation, call.id, machinery())
      assert {:ok, :failed} = step(run)
      assert length(ScriptedModel.requests()) == 1
    end

    test "revised, and approved again as it was: it is the same approval", %{
      mission: mission,
      call: call,
      nurse: nurse
    } do
      Domain.revise_mission!(mission, %{max_output_tokens: 8}, actor: nurse)
      back = Domain.revise_mission!(reread(mission), %{max_output_tokens: nil}, actor: nurse)
      Domain.approve_mission!(back, Approval.digest(back), actor: nurse)
      assert {:ok, :succeeded} = Executor.execute(Invocation, call.id, machinery())
    end

    for mode <- [:eval, :shadow] do
      test "retired: #{mode} runs of the mission stop too", %{nurse: nurse, version: version} do
        mission = approved!(version, nurse, %{write_scope: %{}})
        run = start!(mission, nurse, %{mode: unquote(mode), fixtures: %{}})
        Domain.retire_mission!(mission, actor: nurse)
        assert {:ok, :failed} = step(run)
        assert %{error_code: "mission_not_approved"} = reload(run)
        assert length(ScriptedModel.requests()) == 1
      end
    end

    test "retired while a worker was down: its unanswered reads are not made again", %{
      mission: mission,
      nurse: nurse
    } do
      run = start!(mission, nurse)
      ScriptedModel.script!([{:tools, [{"r1", "checks_in_run", %{}}]}])
      dies = fn -> Application.put_env(:ash_agent, :die_reading_in_run, true) end
      on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_in_run) end)

      dies.()
      catch_exit(step(run))
      run |> reload() |> Ash.Seed.update!(%{lease_expires_at: ~U[2026-01-01 00:00:00.000000Z]})
      run |> reload() |> Domain.recover_run!(machinery())
      Domain.retire_mission!(mission, actor: nurse)

      # Were the read made again, the step would die in it.
      dies.()
      assert {:ok, :failed} = step(run)
      assert %{error_code: "mission_not_approved"} = reload(run)
    end

    test "deleted, where that clears the run's reference to it: it does not run", %{
      run: run,
      call: call
    } do
      run |> reload() |> Ash.Seed.update!(%{mission_id: nil})
      assert {:ok, :stale} = Executor.execute(Invocation, call.id, machinery())
      assert {:ok, :failed} = step(run)
      assert checks() == []
    end

    test "can be ended where every write to a mission takes a lock", %{
      mission: mission,
      nurse: nurse
    } do
      Audited.on()
      on_exit(&Audited.off/0)
      assert %{status: :retired} = Domain.retire_mission!(mission, actor: nurse)
    end

    test "revised after the call was asked for: it does not run", %{
      mission: mission,
      call: call,
      nurse: nurse
    } do
      Domain.revise_mission!(mission, %{max_tool_calls: 99}, actor: nurse)
      {:ok, _outcome} = Executor.execute(Invocation, call.id, machinery())
      assert checks() == []
    end

    test "retired once the call is claimed: it finishes, and is recorded", %{
      mission: mission,
      run: run,
      call: call,
      nurse: nurse
    } do
      {:ok, claimed} = Executor.claim(call, machinery())
      Domain.retire_mission!(mission, actor: nurse)
      assert {:ok, :succeeded} = Executor.run_claimed(claimed, machinery())
      assert [%{status: :succeeded}] = Ash.read!(Invocation)

      # The run reads what came back before it ends.
      assert {:ok, :failed} = step(run)
      assert [:assistant, :tool] = Enum.map(steps(run), & &1.role)
    end

    test "retired while work is out: the receipt is recorded, and restores nothing", %{
      run: other,
      nurse: nurse,
      version: version
    } do
      Board.start!()
      refer = "AshAgent.Test.CredentialCheck.refer"
      mission = approved!(version, nurse, %{write_scope: %{"actions" => [refer, @record]}})
      run = start!(mission, nurse)
      parent = %{run_id: run.id, step_seq: 1, tool_call_id: "by-hand"}
      args = %{"licence_number" => "RN-1"}
      call = Domain.invoke!(refer, args, %{key: "test:#{run.id}", parent: parent}, actor: nurse)
      {:ok, :dispatched} = Executor.execute(Invocation, call.id, machinery())
      Domain.retire_mission!(mission, actor: nurse)

      receipt = %{outcome: :succeeded, via: "callback", effect_ref: "SYNTHETIC-REF-1"}
      waiting = Domain.get_invocation!(call.id)
      assert %{status: :succeeded} = Domain.complete_external!(waiting, receipt)

      assert %{status: :rejected, error_code: "mission_not_approved"} = request!(run, nurse)
      # Another mission's run is untouched.
      assert %{status: :ready} = request!(other, nurse)
    end
  end

  describe "a term nothing enforces" do
    test "actions are enforced: the mission is defined", %{version: version} do
      assert {:ok, _mission} = define(version, %{write_scope: %{"actions" => [@record]}})
    end

    test "paths, with no enforcer declared, are refused with the reason", %{version: version} do
      scope = %{"actions" => [@record], "paths" => ["lib/**"]}
      assert {:error, error} = define(version, %{write_scope: scope})
      assert Exception.message(error) =~ "paths"
    end

    test "a key of no meaning is refused", %{version: version} do
      assert {:error, error} = define(version, %{write_scope: %{"hosts" => ["example.org"]}})
      assert Exception.message(error) =~ "hosts"
    end

    test "a mission written before that was checked cannot be approved", %{
      nurse: nurse,
      version: version
    } do
      {:ok, mission} = define(version, %{})

      {1, _} =
        Repo.update_all("agent_missions", set: [write_scope: %{"paths" => ["lib/**"]}])

      mission = Ash.get!(AshAgent.Test.Mission, mission.id)

      assert {:error, error} =
               Domain.approve_mission(mission, Approval.digest(mission), actor: nurse)

      assert Exception.message(error) =~ "path_enforcer"
    end

    test "paths are a term once the host names what enforces them" do
      scope = %{"paths" => ["lib/**"]}
      assert Scope.problem(scope, nil) =~ "path_enforcer"
      assert Scope.problem(scope, SomeHost.PathGuard) == nil
      assert Scope.problem(%{"paths" => []}, nil) == nil
      assert Scope.problem(%{"actions" => "everything"}, nil) =~ "list of strings"
    end
  end
end

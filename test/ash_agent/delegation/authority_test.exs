# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.AuthorityTest do
  @moduledoc """
  What a child may do is what its parent may do and was asked to give, and no more: the tools,
  the principal, the subject, the write scope and the depth. Asking for more starts nothing.
  """

  use AshAgent.DataCase, async: false

  import AshAgent.Test.Refusal

  import AshAgent.Test.Delegating.Helpers

  alias AshAgent.Invocation.Executor
  alias AshAgent.Mission.Approval
  alias AshAgent.Test.Delegating.{Agents, Invocation, Run}
  alias AshAgent.Test.{Domain, ExecutionIdentity, ScriptedModel}

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = clinic!()
    %{nurse: nurse, run: lead!(nurse)}
  end

  # The delegation was refused, with a fixed code and a reason the model reads, and left
  # nothing behind.
  defp assert_refused(run, input, message) do
    call = asked!(run, input)
    assert {call.status, call.failure_class} == {:failed, :business}
    assert call.error_code == "delegation_refused"
    assert %{"errors" => [%{"message" => reason}]} = call.rejection_details
    assert reason =~ message
    assert children(run) == []
    assert %{delegated: %{}, budget_reserved: 0} = reload(run)
    assert reload(run).delegated == %{}

    ScriptedModel.script!([{:text, "SYNTHETIC: I do it myself"}])
    assert {:ok, :completed} = step(run)

    assert told(run, "d1") == %{
             "error" => "not run: failed",
             "code" => "delegation_refused",
             "errors" => [%{"message" => reason}]
           }
  end

  defp coordinator!(run, tools \\ ["checks_in_run", "delegate"]) do
    ScriptedModel.script!([
      {:tools, [delegate("d1", %{"agent" => "clinic.coordinator", "tools" => tools})]}
    ])

    {_call, child} = delegated!(run)
    child
  end

  defp to_reader(tools),
    do: %{"agent" => "clinic.reader", "variables" => %{"ward" => "A"}, "tools" => tools}

  describe "tools" do
    test "the child is offered what was asked for, and nothing else of either agent's", %{
      run: run
    } do
      ScriptedModel.script!([
        {:tools, [delegate("d1")]},
        {:tools, [record("w1", "RN-1"), {"p1", "credential_check_post_notice", %{}}]}
      ])

      {_call, child} = delegated!(run)
      assert [%{"target" => "AshAgent.Test.CredentialCheck.in_run"}] = child.delegation["tools"]

      assert {:ok, :queued} = step(child)
      assert List.last(ScriptedModel.requests()).tools == ["checks_in_run"]
      assert calls(child) == []
      assert Ash.read!(AshAgent.Test.CredentialCheck, authorize?: false) == []
    end

    test "one the parent does not have is refused, though the child's agent has it", %{run: run} do
      tools = ["checks_in_run", "credential_check_post_notice"]
      assert_refused(run, %{"tools" => tools}, ~s("credential_check_post_notice" is not one of))
    end

    test "one the child's agent does not have is refused, though the parent has it", %{run: run} do
      assert_refused(
        run,
        %{
          "agent" => "clinic.reader",
          "variables" => %{"ward" => "A"},
          "tools" => ["checks_in_run", "credential_check_record"]
        },
        "that agent does not have credential_check_record"
      )
    end

    test "a name that is no tool is refused", %{run: run} do
      assert_refused(run, %{"tools" => ["everything"]}, ~s("everything" is not one of your tools))
    end

    test "a child whose record of its tools is gone, or is not one, has none", %{nurse: nurse} do
      target = "AshAgent.Test.CredentialCheck.in_run"

      for broken <- [
            nil,
            %{},
            %{"tools" => nil},
            %{"tools" => ["checks_in_run"]},
            %{"tools" => [%{"target" => target}]},
            %{"tools" => [%{"target" => target, "target_digest" => "another"}]}
          ] do
        ScriptedModel.script!([{:tools, [delegate("d1")]}, {:tools, [look("r1")]}])
        {_call, child} = nurse |> lead!() |> delegated!()
        child |> set!(delegation: broken) |> step()
        assert List.last(ScriptedModel.requests()).tools == []
      end
    end
  end

  describe "a version that has drifted" do
    test "gives nothing away, though the child's agent has the tool as it is now", %{run: run} do
      ScriptedModel.script!([
        {:tools, [delegate("d1", %{"tools" => ["credential_check_record"]})]}
      ])

      {:ok, :waiting} = step(run)
      version = Domain.latest_published_agent_version!("clinic.lead")

      toolset =
        for entry <- version.toolset do
          if entry["target"] == "AshAgent.Test.CredentialCheck.record",
            do: %{entry | "target_digest" => "of an earlier one"},
            else: entry
        end

      set_row!("agent_versions", version, toolset: toolset)
      [call] = calls(run)
      assert {:ok, :failed} = execute(call)
      assert why(reload(call)) =~ "changed since it was published"
      assert children(run) == []
    end
  end

  describe "who" do
    test "the child runs as the parent does, or as an automation acting for that person", %{
      nurse: nurse,
      run: run
    } do
      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {_call, child} = delegated!(run)
      assert child.executing_principal == run.executing_principal

      publish_automation!(Agents.Helper, "helper-bot")
      other = lead!(nurse)
      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {_call, child} = delegated!(other)

      assert %{type: :automation, id: "helper-bot", on_behalf_of: person} =
               child.executing_principal

      assert person == nurse.id
    end

    test "a child that would run as anyone else is refused", %{run: run} do
      ExecutionIdentity.run_as("clinic.helper", %{type: :person, id: "director"})
      assert_refused(run, %{}, "that agent would run as someone else")
    end

    test "an automation acting for someone else is refused", %{run: run} do
      principal = %{type: :automation, id: "bot", on_behalf_of: "director", agent: "x"}
      ExecutionIdentity.run_as("clinic.helper", principal)
      assert_refused(run, %{}, "that agent would run as someone else")
    end

    test "what an automation delegates to runs as that automation, never as the person", %{
      nurse: nurse
    } do
      publish_automation!(Agents.Lead, "lead-bot")

      for other <- [
            %{type: :person, id: nurse.id},
            %{type: :automation, id: "helper-bot", on_behalf_of: nurse.id, agent: "x"},
            %{type: :automation, id: "lead-bot", on_behalf_of: nil, agent: "x"}
          ] do
        run = lead!(nurse)
        assert %{type: :automation, id: "lead-bot"} = run.executing_principal
        ExecutionIdentity.run_as("clinic.helper", other)
        assert why(asked!(run, %{})) =~ "would run as someone else"
      end

      same = %{type: :automation, id: "lead-bot", on_behalf_of: nurse.id, agent: "clinic.helper"}
      ExecutionIdentity.run_as("clinic.helper", same)
      assert nurse |> lead!() |> asked!(%{}) |> Map.get(:status) == :dispatched
    end

    test "a person who may not start the agent cannot have their agent start it" do
      stranger = %{id: "nurse-#{System.unique_integer([:positive])}"}
      ExecutionIdentity.grant_start(stranger.id, "clinic.lead")
      run = lead!(stranger)
      call = asked!(run, %{})
      assert {call.status, call.failure_class} == {:failed, :denied}
      assert children(run) == []
    end

    test "a person who lost their authority delegates nothing", %{nurse: nurse, run: run} do
      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {:ok, :waiting} = step(run)
      ExecutionIdentity.revoke(nurse.id)
      [call] = calls(run)
      assert {:ok, :failed} = execute(call)
      assert reload(call).failure_class == :denied
      assert children(run) == []
    end
  end

  describe "what" do
    test "the child is about the parent's record, in the parent's tenant", %{nurse: nurse} do
      clinician =
        Domain.register_clinician!(%{name: "SYNTHETIC Dana Reyes", license_number: "RN-1"})

      run =
        lead!(nurse, %{subject_type: "AshAgent.Test.Clinician", subject_id: clinician.id})

      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {_call, child} = delegated!(run)
      assert {child.subject_type, child.subject_id} == {run.subject_type, run.subject_id}
      assert child.clinic_id == run.clinic_id
    end

    test "a child of a tainted run is tainted, and taints its parent", %{nurse: nurse, run: run} do
      set!(run, tainted?: true)
      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {_call, child} = delegated!(run)
      assert child.tainted?

      run = lead!(nurse)

      ScriptedModel.script!([
        {:tools, [delegate("d1")]},
        {:text, "SYNTHETIC: done"},
        report(),
        {:text, "SYNTHETIC: fine"}
      ])

      {_call, child} = delegated!(run)
      refute child.tainted?
      set!(child, tainted?: true)
      {:ok, :queued} = step(child)
      {:ok, :completed} = step(child)
      refute reload(run).tainted?
      {:ok, :completed} = step(run)
      assert reload(run).tainted?
    end

    test "the child's instructions are filled from the variables it declares", %{run: run} do
      ScriptedModel.script!([
        {:tools, [delegate("d1", %{"agent" => "clinic.reader", "variables" => %{"ward" => "B"}})]}
      ])

      {_call, child} = delegated!(run)
      assert child.variables == %{"ward" => "B"}
    end

    test "a missing variable, and one that is not declared, are refused", %{
      run: run,
      nurse: nurse
    } do
      assert_refused(run, %{"agent" => "clinic.reader"}, "gives no value for ward")

      assert_refused(
        lead!(nurse),
        %{"agent" => "clinic.reader", "variables" => %{"ward" => "B", "role" => "admin"}},
        ~s(declares no variable "role")
      )
    end

    test "a request that is not one starts nothing", %{nurse: nurse} do
      for input <- [
            %{"tools" => []},
            %{"tools" => "checks_in_run"},
            %{"task" => nil},
            %{"agent" => nil},
            %{"tool_calls" => 0},
            %{"tool_calls" => -1},
            %{"prompt_tokens" => "many"},
            %{"approve" => true},
            %{"parent_run_id" => Ash.UUID.generate()},
            %{"variables" => "ward"}
          ] do
        run = lead!(nurse)
        call = asked!(run, input)
        assert call.status == :rejected, inspect(input)
        assert children(run) == []
      end
    end
  end

  describe "writes under a mission" do
    defp under_mission!(nurse, scope) do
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
            write_scope: scope
          },
          actor: %{id: "author"}
        )

      mission = Domain.approve_mission!(mission, Approval.digest(mission), actor: %{id: "boss"})
      lead!(nurse, %{mission_id: mission.id})
    end

    test "a tool outside the mission's write scope is refused", %{nurse: nurse} do
      write = %{"tools" => ["credential_check_record"]}
      reviewed = "AshAgent.Test.CredentialCheck.record_reviewed"

      for scope <- [%{}, %{"actions" => []}, %{"actions" => [reviewed]}] do
        call = nurse |> under_mission!(scope) |> asked!(write)
        assert why(call) =~ "credential_check_record is outside the write scope"
      end

      run = under_mission!(nurse, %{"actions" => ["AshAgent.Test.CredentialCheck.record"]})
      assert asked!(run, write).status == :dispatched
      assert %{"write_scope" => %{"actions" => [_]}} = child(run).delegation
      assert child(run).mission_id == nil
    end

    test "a scope nobody approved, or an approval that is over, allows no child", %{
      nurse: nurse
    } do
      write = %{"tools" => ["credential_check_record"]}
      scope = %{"actions" => ["AshAgent.Test.CredentialCheck.record"]}

      run = under_mission!(nurse, %{"actions" => []})
      set_row!("agent_missions", %{id: run.mission_id}, write_scope: scope)
      # The run stops before it can ask.
      ScriptedModel.script!([{:tools, [delegate("d1", write)]}])
      assert {:ok, :failed} = step(run)
      assert ScriptedModel.requests() == []

      # And a call it asked for before the approval was over starts nothing.
      run = under_mission!(nurse, scope)
      ScriptedModel.script!([{:tools, [delegate("d1", write)]}])
      {:ok, :waiting} = step(run)
      AshAgent.Test.Mission |> Ash.get!(run.mission_id) |> Domain.retire_mission!()
      [call] = calls(run)
      assert {:ok, :stale} = execute(call)
      assert child(run) == nil
    end

    test "a child stops with the mission its root works under", %{nurse: nurse} do
      write = %{"tools" => ["credential_check_record"]}
      scope = %{"actions" => ["AshAgent.Test.CredentialCheck.record"]}

      for {retire?, outcome} <- [{false, :succeeded}, {true, :stale}] do
        run = under_mission!(nurse, scope)
        :dispatched = asked!(run, write).status
        child = child(run)
        licence = "RN-#{System.unique_integer([:positive])}"
        ScriptedModel.script!([{:tools, [record("c1", licence)]}])
        {:ok, :waiting} = step(child)
        [call] = calls(child)

        if retire?,
          do: AshAgent.Test.Mission |> Ash.get!(run.mission_id) |> Domain.retire_mission!()

        assert {:ok, ^outcome} = execute(call)
        if retire?, do: assert({:ok, :failed} = step(child))
      end
    end

    test "reading needs no scope", %{nurse: nurse} do
      assert asked!(under_mission!(nurse, %{}), %{}).status == :dispatched
    end
  end

  describe "the call is the parent's own" do
    test "the action run by hand starts nothing", %{nurse: nurse, run: run} do
      input = %{agent: "clinic.helper", task: "SYNTHETIC", tools: ["checks_in_run"]}

      for context <- [%{}, %{ash_agent: %{invocation_id: Ash.UUID.generate(), lease_epoch: 1}}] do
        assert {:error, error} =
                 Run
                 |> Ash.ActionInput.for_action(:delegate, input,
                   actor: nurse,
                   tenant: clinic(),
                   context: context
                 )
                 |> Ash.run_action()

        assert Exception.message(error) =~ "invocation"
      end

      assert children(run) == []
    end

    test "an invocation that names a run it was not asked by starts nothing", %{
      nurse: nurse,
      run: run
    } do
      ScriptedModel.script!([{:tools, [look("r1"), record("w1", "RN-1")]}])
      {:ok, :waiting} = step(run)

      args = %{"agent" => "clinic.helper", "task" => "x", "tools" => ["checks_in_run"]}
      target = "AshAgent.Test.Delegating.Run.delegate"

      forged = fn actor, parent, key ->
        Invocation
        |> Ash.ActionInput.for_action(
          :invoke,
          %{target: target, args: args, key: key, parent: parent},
          actor: actor,
          tenant: clinic()
        )
        |> Ash.run_action!()
      end

      mine = %{run_id: run.id, step_seq: 1, tool_call_id: "x1"}

      for {actor, parent, key} <- [
            {nurse, nil, "k1"},
            {nurse, %{run_id: Ash.UUID.generate()}, "k2"},
            {nurse, %{run_id: run.id}, "k3"},
            # A step that made no such call, under the key it would have.
            {nurse, mine, "run:#{run.id}:1:x1"},
            # A call that step made, of another tool.
            {nurse, %{mine | tool_call_id: "r1"}, "run:#{run.id}:1:r1"},
            # Another person, for a run that is not theirs.
            {%{id: "someone"}, mine, "k4"}
          ] do
        row = forged.(actor, parent, key)
        execute(row)
        assert %{status: :failed, error_code: "delegation_refused"} = reload(row)
      end

      assert children(run) == []
    end

    defp request!(nurse, run, id, args, key) do
      Invocation
      |> Ash.ActionInput.for_action(
        :invoke,
        %{
          target: AshAgent.Delegation.Child.target(Run),
          args: args,
          key: key,
          parent: %{run_id: run.id, step_seq: 1, tool_call_id: id}
        },
        actor: nurse,
        tenant: clinic()
      )
      |> Ash.run_action!()
    end

    test "one whose arguments were sent without `input` is", %{run: run} do
      {id, name, %{"input" => flat}} = delegate("d1")
      ScriptedModel.script!([{:tools, [{id, name, flat}]}])
      {:ok, :waiting} = step(run)
      [call] = calls(run)
      assert {:ok, :dispatched} = execute(call)
    end

    test "a call the step answered itself cannot be taken by someone else's request", %{
      nurse: nurse,
      run: run
    } do
      input = %{
        "licence_number" => "RN-1",
        "clinician_name" => "SYNTHETIC"
      }

      ScriptedModel.script!([
        {:streamed_tools,
         [
           {"d1", "delegate", "{\"input\": not json"},
           {"w1", "credential_check_record_reviewed", Jason.encode!(%{"input" => input})}
         ]}
      ])

      {:ok, :waiting} = step(run)
      {_id, _name, %{"input" => args}} = delegate("d1")
      row = request!(nurse, run, "d1", args, "run:#{run.id}:1:d1")
      assert {:ok, :failed} = execute(row)
      assert why(reload(row)) =~ "the run did not make this call"
      assert children(run) == []
    end

    test "nor a call of another tool that was sent the same arguments", %{
      nurse: nurse,
      run: run
    } do
      {_id, _name, %{"input" => args}} = delegate("d1")
      misread = {"r1", "checks_in_run", %{"input" => args}}
      ScriptedModel.script!([{:tools, [misread, record("w1", "RN-1")]}])
      {:ok, :waiting} = step(run)
      row = request!(nurse, run, "r1", args, "run:#{run.id}:1:r1")
      assert {:ok, :failed} = execute(row)
      assert why(reload(row)) =~ "the run did not make this call"
    end

    test "nor one past the calls a coordinator had left", %{nurse: nurse, run: run} do
      coordinator = coordinator!(run, ["delegate", "checks_in_run"])
      reads = for i <- 1..coordinator.envelope["tool_calls"], do: look("r#{i}")
      ScriptedModel.script!([{:tools, reads ++ [delegate("d9", to_reader(["checks_in_run"]))]}])
      step(coordinator)
      assert calls(coordinator) == []
      set!(coordinator, status: "waiting", blocked_on: "tools")
      {_id, _name, %{"input" => args}} = delegate("d9", to_reader(["checks_in_run"]))
      row = request!(nurse, coordinator, "d9", args, "run:#{coordinator.id}:1:d9")
      assert {:ok, :failed} = execute(row)
      assert why(reload(row)) =~ "the run did not make this call"
    end

    test "a call the run made starts nothing under another key, or with other arguments", %{
      nurse: nurse,
      run: run
    } do
      ScriptedModel.script!([{:tools, [delegate("d1"), delegate("d2")]}])
      {:ok, :waiting} = step(run)
      [d1, d2] = calls(run)

      again = request!(nurse, run, "d1", d1.args, "another key")
      assert {:ok, :failed} = execute(again)
      assert why(reload(again)) =~ "the run did not make this call"

      # Someone was faster than the step, under the key it would have used.
      delete_call!(d2)
      other = Map.put(d2.args, "task", "SYNTHETIC: another task")

      for {person, args} <- [{nurse, other}, {%{id: "someone"}, d2.args}] do
        taken = request!(person, run, "d2", args, d2.invocation_key)
        assert {:ok, :failed} = execute(taken)
        assert why(reload(taken)) =~ "the run did not make this call"
        delete_call!(taken)
      end

      assert children(run) == []
    end

    test "a run of another tenant is not there", %{nurse: nurse, run: run} do
      ScriptedModel.script!([{:tools, [delegate("d1")]}])
      {:ok, :waiting} = step(run)
      [call] = calls(run)

      other = [actor: %{id: "machinery"}, tenant: "clinic-b"]

      row =
        Invocation
        |> Ash.ActionInput.for_action(
          :invoke,
          %{
            target: call.target,
            args: call.args,
            key: call.invocation_key,
            parent: %{run_id: run.id, step_seq: call.step_seq, tool_call_id: "d1"}
          },
          actor: nurse,
          tenant: "clinic-b"
        )
        |> Ash.run_action()

      with {:ok, %{status: :ready} = row} <- row do
        AshAgent.Invocation.Executor.execute(Invocation, row.id, other)

        assert why(Ash.get!(Invocation, row.id, tenant: "clinic-b")) =~
                 "the run that asked does not exist"
      end

      assert children(run) == []
      assert Ash.read!(Run, tenant: "clinic-b") == []
    end

    test "a run that is not live delegates nothing", %{nurse: nurse} do
      run = lead!(nurse, %{mode: :eval, fixtures: %{}})
      call = asked!(run, %{})
      assert call.status == :failed
      assert children(run) == []
    end
  end

  describe "depth" do
    test "a child that may write is never given delegate", %{run: run} do
      publish!(Agents.WritingCoordinator)
      ExecutionIdentity.grant_start(run.executing_principal.id, "clinic.writing_coordinator")

      assert_refused(
        run,
        %{"agent" => "clinic.writing_coordinator", "tools" => ["delegate"]},
        "only an agent that just coordinates reads may delegate further"
      )
    end

    test "a coordinator may have readers below it, on its own share", %{run: run} do
      coordinator = coordinator!(run)
      ScriptedModel.script!([{:tools, [delegate("g1", to_reader(["checks_in_run"]))]}])
      {_call, reader} = delegated!(coordinator)

      assert reader.parent_run_id == coordinator.id
      assert reader.root_run_id == run.id
      assert reader.budget_limit <= div(coordinator.budget_limit * 2, 5)
      assert reader.delegation["grant"]["tokens"] == reload(coordinator).budget_reserved
    end

    test "a coordinator gives only what it was given, not all its version holds", %{run: run} do
      coordinator = coordinator!(run, ["delegate"])

      ScriptedModel.script!([{:tools, [delegate("g1", to_reader(["checks_in_run"]))]}])
      {:ok, :waiting} = step(coordinator)
      [call] = calls(coordinator)
      execute(call)
      assert why(reload(call)) =~ ~s("checks_in_run" is not one of your tools)
      assert children(coordinator) == []
    end

    test "a coordinator cannot hand delegate on: there is no third level", %{run: run} do
      coordinator = coordinator!(run)

      assert why(asked!(coordinator, to_reader(["delegate"]))) =~
               "may give its own child only tools that read"

      assert children(coordinator) == []
    end

    test "a run at the second level cannot delegate, whatever its record says", %{run: run} do
      coordinator = coordinator!(run)
      ScriptedModel.script!([{:tools, [delegate("g1", to_reader(["checks_in_run"]))]}])
      {_call, reader} = delegated!(coordinator)

      delegate = coordinator.delegation["tools"] |> Enum.find(&(&1["target"] =~ "delegate"))
      tools = reader.delegation["tools"] ++ [delegate]
      reader = set!(reader, delegation: %{reader.delegation | "tools" => tools})

      assert why(asked!(reader, to_reader(["checks_in_run"]))) =~
               "a run this deep cannot delegate further"
    end

    test "a coordinator whose version is no longer published delegates nothing", %{run: run} do
      coordinator = coordinator!(run)
      ScriptedModel.script!([{:tools, [delegate("g1", to_reader(["checks_in_run"]))]}])
      {:ok, :waiting} = step(coordinator)

      "clinic.coordinator"
      |> Domain.latest_published_agent_version!()
      |> Domain.retire_agent_version!()

      [call] = calls(coordinator)
      execute(call)
      assert why(reload(call)) =~ "only while its version is the published one"
      assert children(coordinator) == []
    end
  end

  describe "children that write" do
    defp write(id), do: delegate(id, %{"tools" => ["credential_check_record"]})

    test "work one at a time, beside any that read", %{run: run} do
      small = %{"prompt_tokens" => 500, "output_tokens" => 500, "tool_calls" => 1}

      ScriptedModel.script!([
        {:tools,
         [
           delegate("a", Map.put(small, "tools", ["credential_check_record"])),
           delegate("b", Map.put(small, "tools", ["credential_check_record"])),
           delegate("c", small)
         ]}
      ])

      {:ok, :waiting} = step(run)
      [a, b, c] = calls(run)
      assert {:ok, :dispatched} = execute(a)
      assert {:ok, :failed} = execute(b)
      assert {:ok, :dispatched} = execute(c)
      assert why(reload(b)) =~ "another child that writes is still at work"
    end

    test "one that ended while its call was being made is still writing", %{run: run} do
      share = %{"prompt_tokens" => 300, "output_tokens" => 300, "tool_calls" => 1}
      write = Map.put(share, "tools", ["credential_check_record"])

      ScriptedModel.script!([
        {:tools, [delegate("d1", write), delegate("d2", write), delegate("d3", write)]},
        {:tools, [record("w1", "RN-1")]}
      ])

      {:ok, :waiting} = step(run)
      [d1, d2, d3] = calls(run)
      {:ok, :dispatched} = execute(d1)
      first = child(run)
      {:ok, :waiting} = step(first)
      [w1] = calls(first)
      {:ok, claimed} = Executor.claim(w1, opts())
      {:ok, _} = act(first, :request_cancel)

      assert {:ok, :failed} = execute(d2)
      assert why(reload(d2)) =~ "a call of another child that writes has not finished"

      {:ok, :succeeded} = Executor.run_claimed(claimed, opts())
      assert {:ok, :dispatched} = execute(d3)
    end

    test "take turns: the next may start when the first has ended", %{run: run} do
      ScriptedModel.script!([
        {:tools, [write("a")]},
        {:text, "x"},
        report(),
        {:tools, [write("b")]}
      ])

      {_call, child} = delegated!(run)
      {:ok, :queued} = step(child)
      {:ok, :completed} = step(child)
      {:ok, :waiting} = step(run)
      [_a, b] = calls(run)
      assert {:ok, :dispatched} = execute(b)
    end
  end

  defp publish!(agent),
    do: agent |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})

  defp publish_automation!(agent, name) do
    agent.__agent__()
    |> AshAgent.Agent.content()
    |> Domain.create_agent_draft!()
    |> Domain.publish_agent_version!(%{authority: %{"type" => "automation", "name" => name}})
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ExecutionFragmentsTest do
  use AshAgent.DataCase, async: false

  alias AshAgent.Test.Domain

  @run_id "0193a000-0000-7000-8000-000000000001"

  describe "AshAgent.Workspace" do
    test "is provisioned creating, made ready, then torn down" do
      ws =
        Domain.provision_workspace!(%{
          path: "/work/a",
          base: "main",
          branch: "agent/a",
          lease: "l1"
        })

      assert ws.status == :creating

      ws = Domain.ready_workspace!(ws)
      assert ws.status == :ready
      assert ws.ready_at

      ws = Domain.tear_down_workspace!(ws)
      assert ws.status == :torn_down
      assert ws.torn_down_at
    end

    test "a torn-down workspace is not torn down or made ready again" do
      ws = Domain.provision_workspace!(%{path: "/work/b"}) |> Domain.tear_down_workspace!()
      assert {:error, _} = Domain.tear_down_workspace(ws)
      assert {:error, _} = Domain.ready_workspace(ws)
    end

    test "only a workspace being created can fail" do
      ws = Domain.provision_workspace!(%{path: "/work/c"})
      assert Domain.fail_workspace!(ws, %{failure: "no space"}).status == :failed
      ready = Domain.provision_workspace!(%{path: "/work/d"}) |> Domain.ready_workspace!()
      assert {:error, _} = Domain.fail_workspace(ready, %{failure: "late"})
    end
  end

  describe "AshAgent.ToolCall" do
    test "journals calls in order and refuses a repeated seq" do
      call = %{
        run_id: @run_id,
        seq: 1,
        tool: "read_file",
        args: %{"path" => "a.ex"},
        paths: ["a.ex"]
      }

      row = Domain.record_tool_call!(call)
      assert row.status == :ok
      assert row.paths == ["a.ex"]
      assert {:error, _} = Domain.record_tool_call(call)
      assert {:ok, _} = Domain.record_tool_call(%{call | seq: 2, tool: "run_tests"})
    end

    test "keeps the digests a call is given, and none for a call that gives none" do
      with = %{
        run_id: @run_id,
        seq: 7,
        tool: "edit_file",
        digest_before: "aa",
        digest_after: "bb"
      }

      row = Domain.record_tool_call!(with)
      assert {row.digest_before, row.digest_after} == {"aa", "bb"}

      none = Domain.record_tool_call!(%{run_id: @run_id, seq: 8, tool: "read_file"})
      assert {none.digest_before, none.digest_after} == {nil, nil}
    end

    @selector "ash:v0:MyClinic.Referrals.Referral#actions/accept"

    defp journaled(attrs) do
      %{run_id: @run_id, seq: 1, tool: "edit_file"}
      |> Map.merge(attrs)
      |> Domain.record_tool_call()
    end

    # What the column holds, not what the create returned.
    defp stored(id), do: Ash.get!(AshAgent.Test.ToolCall, id, authorize?: false).symbols

    test "keeps the symbols a call is given, in order" do
      symbols = [@selector, "ash:v0:MyClinic.Referrals.Referral#attributes/status"]
      assert {:ok, row} = journaled(%{symbols: symbols})
      assert stored(row.id) == symbols
    end

    test "symbols never given are nil, which is not the empty list" do
      assert {:ok, absent} = journaled(%{seq: 1})
      assert {:ok, unknown} = journaled(%{seq: 2, symbols: nil})
      assert {:ok, none} = journaled(%{seq: 3, symbols: []})
      assert {stored(absent.id), stored(unknown.id), stored(none.id)} == {nil, nil, []}
    end

    test "symbols are a list of strings, each one something" do
      for bad <- [@selector, [42], [%{"id" => @selector}], [nil], [""], [@selector, " "]] do
        assert {:error, %Ash.Error.Invalid{errors: errors}} = journaled(%{symbols: bad})
        assert Enum.all?(errors, &(&1.field == :symbols)), "#{inspect(bad)}: #{inspect(errors)}"
      end
    end

    test "symbols past a cap refuse the row, and are never cut" do
      longest = String.duplicate("a", 512)
      assert {:ok, row} = journaled(%{seq: 1, symbols: List.duplicate(longest, 500)})
      assert length(stored(row.id)) == 500

      for over <- [[longest <> "a"], List.duplicate(@selector, 501)] do
        assert {:error, %Ash.Error.Invalid{}} = journaled(%{seq: 2, symbols: over})
      end
    end

    test "a selector's form is the writer's to get right" do
      assert {:ok, row} = journaled(%{symbols: ["not a selector"]})
      assert stored(row.id) == ["not a selector"]
    end

    test "symbols are not written once the row is" do
      assert {:ok, row} = journaled(%{})

      assert_raise ArgumentError, fn ->
        Ash.Changeset.for_update(row, :update, %{symbols: [@selector]})
      end

      assert {:error, %Ash.Error.Invalid{}} = journaled(%{symbols: [@selector]})
      assert stored(row.id) == nil
    end

    test "has no update or destroy action" do
      actions = AshAgent.Test.ToolCall |> Ash.Resource.Info.actions() |> Enum.map(& &1.type)
      assert Enum.sort(Enum.uniq(actions)) == [:create, :read]
    end
  end

  describe "AshAgent.Checkpoint" do
    test "records the seven fields and the kind" do
      cp =
        Domain.record_checkpoint!(%{
          run_id: @run_id,
          seq: 1,
          kind: :restart,
          goal: "g",
          next_action: "run the tests",
          failed_hypotheses: ["it is the cache"]
        })

      assert cp.kind == :restart
      assert cp.failed_hypotheses == ["it is the cache"]
      assert cp.changes == []
    end

    test "restarts are countable" do
      for {seq, kind} <- [{1, :progress}, {2, :restart}, {3, :restart}] do
        Domain.record_checkpoint!(%{run_id: @run_id, seq: seq, kind: kind})
      end

      restarts = Enum.count(Domain.list_checkpoints!(), &(&1.kind == :restart))
      assert restarts == 2
    end

    test "has no update or destroy action" do
      types =
        AshAgent.Test.Checkpoint
        |> Ash.Resource.Info.actions()
        |> Enum.map(& &1.type)
        |> Enum.uniq()

      assert Enum.sort(types) == [:create, :read]
    end
  end

  describe "AshAgent.Objection" do
    defp objection(severity \\ :block) do
      Domain.raise_objection!(%{
        run_id: @run_id,
        gate: "dsl_file",
        severity: severity,
        path: "lib/a.ex",
        markers: ["actions do"]
      })
    end

    test "opens, then is heeded" do
      o = objection()
      assert o.status == :open
      o = Domain.heed_objection!(o, %{resolved_by: "run"})
      assert o.status == :heeded
      assert o.resolved_at
    end

    test "an override needs a reason" do
      o = objection()
      assert {:error, _} = Domain.override_objection(o, %{resolved_by: "ana"})
      o = Domain.override_objection!(o, %{resolved_by: "ana", resolution_note: "generated file"})
      assert o.status == :overridden
    end

    test "a resolved objection is not resolved again" do
      o = objection(:nudge) |> Domain.heed_objection!()
      assert {:error, _} = Domain.override_objection(o, %{resolution_note: "x"})
    end

    test "severity is nudge or block" do
      assert {:error, _} = Domain.raise_objection(%{run_id: @run_id, gate: "g", severity: :allow})
    end
  end

  describe "AshAgent.Roles" do
    test "names the four roles with instructions" do
      assert AshAgent.Roles.roles() == [:planner, :coder, :reviewer, :verifier]

      for role <- AshAgent.Roles.roles(),
          do: assert(AshAgent.Roles.instructions(role) =~ "{{goal}}")
    end

    test "variables are read the way a version reads them" do
      assert AshAgent.Roles.variables(:coder) == ["goal", "task"]
      assert AshAgent.Roles.variables(:reviewer) == ["goal", "change_summary"]
      assert AshAgent.Roles.variables(:verifier) == ["goal", "acceptance"]
      assert AshAgent.Roles.variables(:planner) == ["goal"]
    end

    test "a role's text becomes a draft version" do
      agent =
        Domain.create_agent_draft!(%{
          key: "role_coder_#{System.unique_integer([:positive])}",
          instructions: AshAgent.Roles.instructions(:coder),
          model_profile: "default",
          toolset: [],
          limits: %{"max_steps" => 5}
        })

      assert agent.status == :draft
      assert AshAgent.AgentVersion.Definition.variables(agent.instructions) == ["goal", "task"]
    end
  end
end

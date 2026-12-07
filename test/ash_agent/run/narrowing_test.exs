# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.NarrowingTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias AshAgent.Mission.Approval
  alias AshAgent.Run.{Narrowing, Stepper}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  @agent "clinic.check_reader"
  @read_target "AshAgent.Test.CredentialCheck.read"
  @in_run_target "AshAgent.Test.CredentialCheck.in_run"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp published! do
    CheckReader
    |> Domain.register_agent!()
    |> Domain.publish_agent_version!(%{})
  end

  defp targets(version), do: Enum.map(version.toolset, & &1["target"])

  defp start(nurse, narrowing),
    do: Domain.start_run(@agent, "SYNTHETIC: check RN-1", %{narrowing: narrowing}, actor: nurse)

  describe "validate/3 (pure)" do
    setup do
      version = %{
        toolset: [%{"target" => "A.read"}, %{"target" => "A.write"}],
        limits: %{max_steps: 6, token_budget: 10_000},
        instructions: "Check {{goal}} within {{scope}}."
      }

      %{version: version}
    end

    test "no narrowing is nil", %{version: version} do
      assert {:ok, nil} = Narrowing.validate(nil, version)
      assert {:ok, nil} = Narrowing.validate(%{}, version)
    end

    test "a subset of the toolset is kept, sorted and de-duplicated", %{version: version} do
      assert {:ok, %{"tools" => ["A.read"]}} =
               Narrowing.validate(%{tools: ["A.read", "A.read"]}, version)
    end

    test "a tool the version does not pin is a widening and is refused", %{version: version} do
      assert {:error, message} = Narrowing.validate(%{"tools" => ["A.read", "B.delete"]}, version)
      assert message =~ "only removes tools"
      assert message =~ "B.delete"
    end

    test "a limit above the version's is refused, one at or below is kept", %{version: version} do
      assert {:error, message} = Narrowing.validate(%{limits: %{token_budget: 20_000}}, version)
      assert message =~ "only lowers limits"

      assert {:ok, %{"limits" => %{"token_budget" => 2_000, "max_tool_calls" => 3}}} =
               Narrowing.validate(%{limits: %{token_budget: 2_000, max_tool_calls: 3}}, version)
    end

    test "unknown keys and undeclared or clashing variables are refused", %{version: version} do
      assert {:error, "names what a narrowing cannot hold: tenant"} =
               Narrowing.validate(%{tenant: "x"}, version)

      assert {:error, message} = Narrowing.validate(%{variables: %{"other" => "x"}}, version)
      assert message =~ "declare no other"

      assert {:error, message} =
               Narrowing.validate(%{variables: %{"goal" => "a"}}, version, %{"goal" => "b"})

      assert message =~ "a value other than the run's"

      assert {:ok, %{"variables" => %{"goal" => "a"}}} =
               Narrowing.validate(%{variables: %{goal: "a"}}, version, %{"goal" => "a"})
    end

    test "write_scope globs are relative and bound writes", %{version: version} do
      assert {:error, _} = Narrowing.validate(%{write_scope: ["/etc/*"]}, version)
      assert {:error, _} = Narrowing.validate(%{write_scope: ["lib/../x"]}, version)

      {:ok, narrowing} = Narrowing.validate(%{write_scope: ["lib/**/*.ex", "README.md"]}, version)

      assert Narrowing.write_allowed?(narrowing, "lib/a.ex")
      assert Narrowing.write_allowed?(narrowing, "lib/a/b/c.ex")
      assert Narrowing.write_allowed?(narrowing, "README.md")
      refute Narrowing.write_allowed?(narrowing, "lib/a.exs")
      refute Narrowing.write_allowed?(narrowing, "test/a.ex")
      assert Narrowing.write_allowed?(nil, "anything")
    end

    test "a narrowing glob is inside a scope glob only when the scope covers it" do
      assert Narrowing.within_scope?("lib/a.ex", ["lib/**"])
      assert Narrowing.within_scope?("lib/**", ["lib/**"])
      refute Narrowing.within_scope?("lib/**", ["lib/*"])
      refute Narrowing.within_scope?("test/**", ["lib/**"])
      refute Narrowing.within_scope?("**", ["lib/**"])
    end

    test "the digest is stable whatever the key spelling or order", %{version: version} do
      {:ok, a} =
        Narrowing.validate(%{tools: ["A.write", "A.read"], decided_by: "rule:7"}, version)

      {:ok, b} =
        Narrowing.validate(%{"decided_by" => "rule:7", "tools" => ["A.read", "A.write"]}, version)

      assert Narrowing.digest(a) == Narrowing.digest(b)
      assert Narrowing.digest(a) =~ ~r/^[0-9a-f]{64}$/
      assert Narrowing.digest(nil) == nil
    end

    test "effective limits take the lower of version and narrowing" do
      assert %{"max_steps" => 2, "token_budget" => 10_000, "deadline" => 60} =
               Narrowing.effective_limits(
                 %{max_steps: 6, token_budget: 10_000},
                 %{"limits" => %{"max_steps" => 2, "deadline" => 60}}
               )
    end
  end

  describe "a narrowed run" do
    test "records the narrowing and its digest, and clamps the budget", %{nurse: nurse} do
      version = published!()

      assert {:ok, run} =
               start(nurse, %{
                 tools: [@read_target],
                 limits: %{token_budget: 2_500, max_steps: 2},
                 decided_by: "chooser:explore"
               })

      assert run.narrowing == %{
               "tools" => [@read_target],
               "limits" => %{"token_budget" => 2_500, "max_steps" => 2},
               "decided_by" => "chooser:explore"
             }

      assert run.narrowing_digest == Narrowing.digest(run.narrowing)
      assert run.budget_limit == 2_500
      assert run.agent_version_id == version.id
    end

    test "a narrowing that adds a tool is refused and no run starts", %{nurse: nurse} do
      published!()

      assert {:error, %Ash.Error.Invalid{} = error} =
               start(nurse, %{tools: [@read_target, "AshAgent.Test.Board.delete_everything"]})

      assert Exception.message(error) =~ "only removes tools"
      assert Repo.aggregate(from(r in "agent_runs", select: r.id), :count) == 0
    end

    test "a budget above the version's is refused", %{nurse: nurse} do
      published!()

      assert {:error, %Ash.Error.Invalid{} = error} =
               start(nurse, %{limits: %{token_budget: 50_000}})

      assert Exception.message(error) =~ "only lowers limits"
    end

    test "the step offers the model only the narrowed tools", %{nurse: nurse} do
      version = published!()
      assert @read_target in targets(version) and length(targets(version)) > 2

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      {:ok, run} = start(nurse, %{tools: [@read_target, @in_run_target]})

      assert {:ok, :completed} = Stepper.step(Run, run.id, actor: %{id: "machinery"})

      assert [request] = ScriptedModel.requests()
      assert Enum.sort(request.tools) == ["checks_in_run", "credential_check_read"]
    end

    test "under a mission, a narrowing may only shrink the approved write scope", %{nurse: nurse} do
      version = published!()

      mission =
        Domain.define_mission!(
          %{
            goal_item: "SYNTHETIC-ITEM-1",
            goal_version: 1,
            criteria: [%{"id" => "AC-1", "version" => 1, "wording" => "done"}],
            criteria_lock: "lock-1",
            agent_key: @agent,
            agent_version_id: version.id,
            write_scope: %{"paths" => ["lib/**"]}
          },
          actor: %{id: "author"}
        )

      mission = Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)

      assert {:ok, run} =
               Domain.start_run(
                 @agent,
                 "SYNTHETIC: check RN-1",
                 %{mission_id: mission.id, narrowing: %{write_scope: ["lib/a.ex"]}},
                 actor: nurse
               )

      assert run.narrowing["write_scope"] == ["lib/a.ex"]

      assert {:error, error} =
               Domain.start_run(
                 @agent,
                 "SYNTHETIC: check RN-1",
                 %{mission_id: mission.id, narrowing: %{write_scope: ["test/**"]}},
                 actor: nurse
               )

      assert Exception.message(error) =~ "cannot widen the mission's write scope"
      assert Exception.message(error) =~ "test/**"
      assert Exception.message(error) =~ "lib/**"
    end

    test "a narrowed tool-call limit stops the run before the version's would", %{nurse: nurse} do
      published!()
      {:ok, run} = start(nurse, %{limits: %{max_tool_calls: 1}})

      # The version allows 8 tool calls; the narrowing allows 1.
      Repo.update_all(
        from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: [tool_call_count: 1]
      )

      assert {:ok, :waiting} = Stepper.step(Run, run.id, actor: %{id: "machinery"})

      assert %{status: :waiting, blocked_on: :limit, error_code: "max_tool_calls"} =
               Domain.get_run!(run.id)

      assert ScriptedModel.requests() == []
    end

    test "a narrowed deadline is the run's, not the version's", %{nurse: nurse} do
      published!()
      {:ok, run} = start(nurse, %{limits: %{deadline: 60}})

      # The version's deadline is an hour; the narrowing's is a minute.
      assert DateTime.diff(run.deadline_at, DateTime.utc_now()) in 50..60
    end

    test "a narrowed step limit stops the run before the version's would", %{nurse: nurse} do
      published!()
      {:ok, run} = start(nurse, %{limits: %{max_steps: 2}})

      # The version allows 6 model calls; the narrowing allows 2.
      {1, _} =
        Repo.update_all(
          from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
          set: [step_count: 2]
        )

      assert {:ok, :waiting} = Stepper.step(Run, run.id, actor: %{id: "machinery"})

      assert %{status: :waiting, blocked_on: :limit, error_code: "max_steps"} =
               Domain.get_run!(run.id)

      assert ScriptedModel.requests() == []
    end
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.CachedTokensTest do
  @moduledoc "What a call read from its provider's cache is recorded, and never spent."
  use AshAgent.DataCase, async: false

  alias AshAgent.Delegation.Grant
  alias AshAgent.Mission.{Account, Approval}
  alias AshAgent.Run.{Budget, Stepper}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  @agent "clinic.check_reader"
  @answer {:text, ~s({"missing": 0})}

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_prepare)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse, version: version}
  end

  defp machinery, do: [actor: %{id: "machinery"}]
  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  defp start!(nurse), do: Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)

  defp mission!(nurse, version, attrs) do
    mission =
      Domain.define_mission!(
        Map.merge(
          %{
            goal_item: "SYNTHETIC-ITEM-1",
            goal_version: 1,
            criteria: [
              %{
                "id" => "AC-1",
                "version" => 1,
                "wording" => "SYNTHETIC: the answer says nothing is missing.",
                "observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]
              }
            ],
            criteria_lock: "lock-1",
            agent_key: @agent,
            agent_version_id: version.id
          },
          attrs
        ),
        actor: %{id: "author"}
      )

    Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
  end

  defp usage(fields), do: Map.merge(%{input_tokens: 100, output_tokens: 8}, fields)

  defp cached(tokens),
    do: usage(%{cached_tokens: tokens, input_includes_cached: true})

  # {spent, the provider's prompt total, cached reads, output} after one call reporting `usage`.
  defp settled(nurse, usage) do
    ScriptedModel.script!([{:usage, usage, @answer}])
    run = start!(nurse)
    assert {:ok, :completed} = step(run)
    run = reload(run)
    assert {run.budget_reserved, run.budget_holds} == {0, %{}}

    {run.budget_spent, run.prompt_tokens_used, run.cached_prompt_tokens_used,
     run.output_tokens_used}
  end

  describe "one call" do
    test "is charged its input less what the cache answered; its total is kept", %{nurse: nurse} do
      assert settled(nurse, cached(96)) == {4 + 8, 100, 96, 8}
    end

    test "with no cache fields is charged at face value", %{nurse: nurse} do
      assert settled(nurse, usage(%{})) == {108, 100, 0, 8}
      assert settled(nurse, usage(%{input_includes_cached: true})) == {108, 100, 0, 8}
    end

    test "that does not say its input includes the cached reads is charged at face value",
         %{nurse: nurse} do
      for says <- [%{}, %{input_includes_cached: nil}, %{input_includes_cached: "true"}] do
        assert settled(nurse, usage(Map.put(says, :cached_tokens, 96))) == {108, 100, 0, 8}
      end
    end

    test "whose provider counts cached reads apart is charged its whole input", %{nurse: nurse} do
      apart = usage(%{cached_tokens: 900, input_includes_cached: false})
      assert settled(nurse, apart) == {108, 100, 0, 8}
    end

    test "that reports more cached than input spends no prompt tokens, never fewer than none",
         %{nurse: nurse} do
      assert settled(nurse, cached(5_000)) == {8, 100, 100, 8}
    end

    test "with cached reads that are no count is charged at face value", %{nurse: nurse} do
      for tokens <- [nil, -96, "96", 96.0] do
        assert settled(nurse, cached(tokens)) == {108, 100, 0, 8}
      end
    end

    test "that writes to the cache is charged for what it wrote", %{nurse: nurse} do
      assert settled(nurse, Map.put(cached(0), :cache_creation_tokens, 90)) == {108, 100, 0, 8}
    end

    test "as a provider's usage normalises, in both ways of counting", %{nurse: nurse} do
      included =
        ReqLLM.Usage.normalize(%{
          "prompt_tokens" => 100,
          "completion_tokens" => 8,
          "prompt_tokens_details" => %{"cached_tokens" => 96}
        })

      assert settled(nurse, included) == {12, 100, 96, 8}

      apart =
        ReqLLM.Usage.normalize(%{
          "input_tokens" => 4,
          "output_tokens" => 8,
          "cache_read_input_tokens" => 96
        })

      assert settled(nurse, apart) == {12, 4, 0, 8}
    end
  end

  describe "settle" do
    test "one call's impossible count cannot give back what another spent", %{nurse: nurse} do
      run = start!(nurse)
      run = Budget.settle(run, %{prompt_tokens: 100, output_tokens: 0}, machinery())

      over = %{prompt_tokens: 10, output_tokens: 0, cached_prompt_tokens: 500}
      run = Budget.settle(run, over, machinery())

      assert {run.budget_spent, run.prompt_tokens_used, run.cached_prompt_tokens_used} ==
               {100, 110, 10}
    end
  end

  describe "a run of many calls" do
    # Two calls of 100 prompt tokens each against a cap of 100: at face value the first alone
    # reaches it.
    test "goes on under its envelope and its token budget while the cache answers",
         %{nurse: nurse, version: version} do
      ScriptedModel.script!([
        {:usage, cached(96), {:text, "many"}},
        {:usage, cached(96), @answer}
      ])

      mission = mission!(nurse, version, %{max_prompt_tokens: 100})
      run = Domain.start_run!(@agent, "SYNTHETIC", %{mission_id: mission.id}, actor: nurse)
      Ash.Seed.update!(reload(run), %{budget_limit: 100})

      assert {:ok, :queued} = step(run)
      assert {:ok, :completed} = step(run)

      run = reload(run)
      assert {run.prompt_tokens_used, run.cached_prompt_tokens_used} == {200, 192}
      assert run.budget_spent == 8 + 16

      # The next run of the mission is given back what the cache answered.
      assert %{"prompt_tokens" => %{spent: 8, held: 0, free: 92}} =
               Account.of(mission, [run])
    end

    test "still waits once what it spent beyond the cache reaches its envelope",
         %{nurse: nurse, version: version} do
      ScriptedModel.script!([
        {:usage, cached(50), {:text, "many"}},
        {:usage, cached(50), @answer}
      ])

      mission = mission!(nurse, version, %{max_prompt_tokens: 50})
      run = Domain.start_run!(@agent, "SYNTHETIC", %{mission_id: mission.id}, actor: nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :waiting} = step(run)
      assert %{blocked_on: :limit, error_code: "envelope_prompt_tokens"} = reload(run)
      assert length(ScriptedModel.requests()) == 1
    end

    test "resumed after a pause, adds to what it had", %{nurse: nurse} do
      ScriptedModel.script!([
        {:usage, cached(96), {:text, "many"}},
        {:usage, cached(90), @answer}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)

      Domain.pause_run!(reload(run), actor: nurse)
      Domain.resume_run!(reload(run), actor: nurse)
      assert {:ok, :completed} = step(run)

      run = reload(run)
      assert {run.prompt_tokens_used, run.cached_prompt_tokens_used} == {200, 186}
      assert run.budget_spent == 14 + 16
    end

    test "begun before cached reads were recorded, keeps what it was charged",
         %{nurse: nurse} do
      ScriptedModel.script!([{:usage, cached(96), @answer}])
      run = start!(nurse)

      Ash.Seed.update!(reload(run), %{
        budget_spent: 108,
        prompt_tokens_used: 100,
        output_tokens_used: 8
      })

      assert {:ok, :completed} = step(run)
      run = reload(run)
      assert {run.budget_spent, run.cached_prompt_tokens_used} == {108 + 12, 96}
      assert %{"prompt_tokens" => 104, "output_tokens" => 16} = Grant.used(run)
    end

    test "continued as a new run, starts its own count", %{nurse: nurse} do
      ScriptedModel.script!([{:usage, cached(96), @answer}, {:usage, cached(90), @answer}])
      run = start!(nurse)
      assert {:ok, :completed} = step(run)

      next = Domain.continue_run!(run.id, "SYNTHETIC: check again.", actor: nurse)
      assert {next.budget_spent, next.cached_prompt_tokens_used} == {0, 0}
      assert {:ok, :completed} = step(next)
      assert %{budget_spent: 18, cached_prompt_tokens_used: 90} = reload(next)
    end
  end
end

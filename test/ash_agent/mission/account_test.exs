# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.AccountTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Mission.Account

  @mission %{
    max_prompt_tokens: nil,
    max_output_tokens: 100,
    max_tool_calls: 10,
    deadline: 60
  }

  defp run(status, fields) do
    Map.merge(
      %{
        id: "run-#{System.unique_integer([:positive])}",
        status: status,
        envelope: %{},
        deadline_at: nil,
        lease_expires_at: nil,
        budget_spent: 0,
        budget_holds: %{},
        prompt_tokens_used: 0,
        cached_prompt_tokens_used: 0,
        output_tokens_used: 0,
        tool_call_count: 0,
        delegated: %{}
      },
      fields
    )
  end

  defp output(runs), do: Account.of(@mission, runs)["output_tokens"]

  test "only the meters the mission limits are in it, and the deadline is not one" do
    assert Account.of(@mission, []) == %{
             "output_tokens" => %{approved: 100, spent: 0, held: 0, free: 100},
             "tool_calls" => %{approved: 10, spent: 0, held: 0, free: 10}
           }
  end

  test "a run at work holds what it was given; one that ended is charged what it used" do
    working = run(:waiting, %{envelope: %{"output_tokens" => 60}, output_tokens_used: 5})
    ended = run(:failed, %{envelope: %{"output_tokens" => 100}, output_tokens_used: 40})

    assert output([working]) == %{approved: 100, spent: 0, held: 60, free: 40}
    assert output([ended]) == %{approved: 100, spent: 40, held: 0, free: 60}
    assert output([ended, working]) == %{approved: 100, spent: 40, held: 60, free: 0}
  end

  test "what its children used is the run's" do
    delegated = %{"spent" => %{"output_tokens" => 30, "tool_calls" => 4}, "held" => %{}}
    ended = run(:completed, %{output_tokens_used: 10, tool_call_count: 1, delegated: delegated})
    account = Account.of(@mission, [ended])
    assert {account["output_tokens"].spent, account["tool_calls"].spent} == {40, 5}
  end

  test "a run cancelled during a model call is charged all it held until its worker's lease ends" do
    ended =
      run(:cancelled, %{
        envelope: %{"output_tokens" => 70},
        output_tokens_used: 5,
        budget_spent: 5
      })

    lease = fn seconds -> DateTime.add(DateTime.utc_now(), seconds, :second) end
    assert output([%{ended | lease_expires_at: lease.(60)}]).spent == 70
    # Settled, with 12 more tokens than the 5 it had.
    assert output([%{ended | output_tokens_used: 17, budget_spent: 17}]).spent == 17

    # The worker is dead. What it held of the token budget is no part of it.
    dead = %{ended | lease_expires_at: lease.(-1), budget_holds: %{"#{ended.id}:3" => 1000}}
    assert output([dead]).spent == 5
  end

  test "a run the mission did not limit when it started may use it all" do
    assert output([run(:running, %{})]).free == 0
  end

  test "a run that overshot leaves nothing, not less" do
    ended = run(:completed, %{envelope: %{"output_tokens" => 100}, output_tokens_used: 130})
    assert output([ended]) == %{approved: 100, spent: 130, held: 0, free: 0}
  end

  test "whatever the runs did, what is given out never passes what was approved" do
    for seed <- 1..200 do
      :rand.seed(:exsss, {seed, seed, seed})

      {runs, given} =
        Enum.reduce(1..8, {[], 0}, fn _start, {runs, live} ->
          case output(runs).free do
            0 ->
              # One of the runs at work ends, having used some of what it held.
              {Enum.map(runs, &finish/1), live}

            free ->
              give = :rand.uniform(free)
              new = run(:running, %{envelope: %{"output_tokens" => give}})
              {[new | runs], live + give}
          end
        end)

      %{approved: approved, spent: spent, held: held, free: free} = output(runs)
      assert given > 0
      assert spent + held + free == approved
    end
  end

  defp finish(%{status: :running, envelope: %{"output_tokens" => given}} = run),
    do: %{run | status: :completed, output_tokens_used: :rand.uniform(given + 1) - 1}

  defp finish(run), do: run
end

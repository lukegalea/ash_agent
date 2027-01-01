# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.GrantTest do
  @moduledoc "The arithmetic of a grant, over plain maps."

  use ExUnit.Case, async: true

  alias AshAgent.Delegation.Grant

  doctest Grant

  @now ~U[2026-01-15 09:00:00.000000Z]
  @id "00000000-0000-4000-8000-000000000001"
  @below "00000000-0000-4000-8000-000000000002"

  defp run(fields \\ %{}) do
    Map.merge(
      %{
        id: @id,
        envelope: %{"prompt_tokens" => 1000, "output_tokens" => 500},
        budget_limit: 1200,
        budget_spent: 0,
        budget_reserved: 0,
        budget_holds: %{},
        prompt_tokens_used: 0,
        cached_prompt_tokens_used: 0,
        output_tokens_used: 0,
        tool_call_count: 0,
        delegated: %{},
        deadline_at: DateTime.add(@now, 1000, :second)
      },
      fields
    )
  end

  defp carve(run, asked \\ %{}, child \\ %{}),
    do: Grant.carve(run, %{"max_tool_calls" => 20}, child, asked, @now)

  describe "the share" do
    test "any number of grants, in any order, leaves 40% and never exceeds the limit" do
      for limit <- 0..120, used <- Enum.take_every(0..limit, 7) do
        unspent = limit - used

        held =
          Enum.reduce(1..6, 0, fn _child, held ->
            cap = Grant.cap(limit, used, held)
            assert cap >= 0
            # At most 40% of what remains free.
            assert cap * 5 <= (unspent - held) * 2
            held + cap
          end)

        # At least 40% of what is unspent is still the run's own.
        assert (unspent - held) * 5 >= unspent * 2
      end
    end

    test "a meter already past its limit gives nothing" do
      assert Grant.cap(10, 15, 0) == 0
      assert Grant.cap(10, 5, 9) == 0
      assert Grant.cap(0, 0, 0) == 0
    end

    test "at small numbers the run that delegates keeps the odd unit" do
      assert Enum.map(0..10, &Grant.cap(&1, 0, 0)) == [0, 0, 0, 1, 1, 2, 2, 2, 3, 3, 4]
    end
  end

  describe "what is asked for" do
    test "left out, it is the most that may be given, and the two token meters share one" do
      assert carve(run()) ==
               {:ok,
                %{
                  "prompt_tokens" => 400,
                  "output_tokens" => 200,
                  "tool_calls" => 8,
                  "seconds" => 400,
                  "tokens" => 480
                }}
    end

    test "named, it is what is given" do
      asked = %{"prompt_tokens" => 30, "output_tokens" => 20, "tool_calls" => 1, "seconds" => 60}
      assert carve(run(), asked) == {:ok, Map.put(asked, "tokens", 50)}
    end

    test "one more than may be given is refused with the most that may" do
      for {meter, most} <- [
            {"prompt_tokens", 400},
            {"output_tokens", 200},
            {"tool_calls", 8},
            {"seconds", 400}
          ] do
        assert {:ok, %{^meter => ^most}} = carve(run(), %{meter => most})

        message =
          "at most #{most} #{meter} can be given, not #{most + 1}: " <>
            "call again with less, or leave #{meter} out to give the most"

        assert carve(run(), %{meter => most + 1}) == {:error, message}
      end
    end

    test "two token amounts that fit only one at a time are refused together" do
      tokens = run(%{budget_limit: 1000})
      fits = %{"prompt_tokens" => 250, "output_tokens" => 150}
      assert {:ok, %{"tokens" => 400}} = carve(tokens, fits)

      assert carve(tokens, %{fits | "output_tokens" => 151}) ==
               {:error,
                "at most 400 tokens in all can be given, not 401: " <>
                  "call again with less, or with only one of the two"}

      assert carve(tokens, fits, %{"token_budget" => 399}) ==
               {:error,
                "that agent may use at most 399 tokens in all, not 400: " <>
                  "call again with less, or with only one of the two"}

      # One left out takes what is left to it, within the one budget.
      assert {:ok, %{"prompt_tokens" => 400, "output_tokens" => 200, "tokens" => 400}} =
               carve(tokens, %{"prompt_tokens" => 400})
    end

    test "what the child's own version allows bounds it too" do
      child = %{"max_tool_calls" => 2, "deadline" => 60, "token_budget" => 90}

      assert {:ok, %{"tool_calls" => 2, "seconds" => 60, "prompt_tokens" => 90, "tokens" => 90}} =
               carve(run(), %{}, child)

      assert carve(run(), %{"tool_calls" => 3}, child) ==
               {:error,
                "that agent may use at most 2 tool_calls, not 3: " <>
                  "call again with less, or leave tool_calls out to give the most"}
    end

    test "a run with no limit on a meter, or too little of it, shares nothing" do
      assert carve(run(%{envelope: %{}, budget_limit: nil})) ==
               {:error, "this run has no limit on prompt_tokens to share"}

      assert carve(run(%{deadline_at: nil})) ==
               {:error, "this run has no limit on seconds to share"}

      assert carve(run(%{tool_call_count: 18})) ==
               {:error, "too few tool_calls are left to share"}

      assert carve(run(%{deadline_at: DateTime.add(@now, -5, :second)})) ==
               {:error, "too few seconds are left to share"}
    end

    test "the smaller of the version's and the envelope's tool calls is the limit" do
      assert {:ok, %{"tool_calls" => 2}} = carve(run(%{envelope: %{"tool_calls" => 5}}))
      assert {:ok, %{"tool_calls" => 8}} = carve(run(%{envelope: %{"tool_calls" => 500}}))
    end

    test "tokens held for another child are not there to share; those of a dead call are" do
      spent = %{budget_spent: 1000, prompt_tokens_used: 800, output_tokens_used: 200}
      assert {:ok, %{"tokens" => 80}} = carve(run(spent))
      assert {:ok, %{"tokens" => 120}} = carve(run(%{budget_holds: %{"#{@below}:0" => 600}}))
      assert {:ok, %{"tokens" => 480}} = carve(run(%{budget_holds: %{"#{@id}:3" => 1200}}))
    end

    test "tokens no step recorded count against both meters" do
      assert {:ok, %{"prompt_tokens" => 320, "output_tokens" => 120}} =
               carve(run(%{budget_spent: 200}))

      assert {:error, reason} = carve(run(%{budget_spent: 500}))
      assert reason =~ "too few output_tokens"
    end
  end

  describe "holding and settling" do
    @grant %{
      "prompt_tokens" => 400,
      "output_tokens" => 200,
      "tool_calls" => 8,
      "tokens" => 480,
      "seconds" => 400
    }

    test "a hold is released for what was used, and the rest can be given again" do
      held = %{run() | delegated: Grant.hold(run(), "a", @grant)}
      assert Grant.held(held, "prompt_tokens") == 400
      assert Grant.held(held, "seconds") == 0

      settled = %{
        held
        | delegated: Grant.settle(held, "a", %{"prompt_tokens" => 100, "tool_calls" => 1})
      }

      assert Grant.held(settled, "prompt_tokens") == 0
      assert Grant.spent(settled, "prompt_tokens") == 100
      assert Grant.spent(settled, "output_tokens") == 0
      assert {:ok, %{"prompt_tokens" => 360, "tool_calls" => 7}} = carve(settled)
    end

    test "two holds add up, and settling one leaves the other" do
      held = %{run() | delegated: Grant.hold(run(), "a", @grant)}
      held = %{held | delegated: Grant.hold(held, "b", @grant)}
      assert Grant.held(held, "tool_calls") == 16
      held = %{held | delegated: Grant.settle(held, "a", %{})}
      assert Grant.held(held, "tool_calls") == 8
    end
  end

  describe "what a finished child is charged" do
    defp used(fields), do: Grant.charge(run(fields), @grant, @now)

    test "what it used, time included" do
      fields = %{
        prompt_tokens_used: 90,
        output_tokens_used: 10,
        tool_call_count: 2,
        budget_spent: 100,
        deadline_at: DateTime.add(@now, 300, :second)
      }

      assert used(fields) == %{
               "prompt_tokens" => 90,
               "output_tokens" => 10,
               "tool_calls" => 2,
               "tokens" => 100,
               "seconds" => 100
             }
    end

    test "what its provider's cache answered is not charged, nor counted as split by nobody" do
      fields = %{
        prompt_tokens_used: 900,
        cached_prompt_tokens_used: 860,
        output_tokens_used: 10,
        budget_spent: 50
      }

      assert %{"prompt_tokens" => 40, "output_tokens" => 10, "tokens" => 50} = used(fields)

      # The control: tokens a dead worker's call spent are still charged to both.
      assert %{"prompt_tokens" => 70, "output_tokens" => 40, "tokens" => 80} =
               used(%{fields | budget_spent: 80})
    end

    test "nothing when it never started" do
      assert %{"prompt_tokens" => 0, "output_tokens" => 0, "tool_calls" => 0, "tokens" => 0} =
               used(%{})
    end

    test "its whole grant when a call of its own is still open, and more when it used more" do
      open = %{budget_holds: %{"#{@id}:3" => 480}, budget_reserved: 480}

      assert %{
               "prompt_tokens" => 400,
               "output_tokens" => 200,
               "tool_calls" => 8,
               "tokens" => 480
             } =
               used(open)

      assert %{"tokens" => 700, "prompt_tokens" => 600} =
               used(
                 Map.merge(open, %{
                   budget_spent: 700,
                   prompt_tokens_used: 600,
                   output_tokens_used: 100
                 })
               )
    end

    test "tokens nobody split are charged to both meters" do
      assert %{"prompt_tokens" => 70, "output_tokens" => 60, "tokens" => 100} =
               used(%{budget_spent: 100, prompt_tokens_used: 40, output_tokens_used: 30})
    end

    test "what its own children used, and all that those still at work hold" do
      fields = %{
        budget_spent: 50,
        budget_holds: %{"#{@below}:0" => 60},
        budget_reserved: 60,
        delegated: %{
          "spent" => %{"prompt_tokens" => 40, "output_tokens" => 10, "tool_calls" => 1},
          "held" => %{
            @below => %{"prompt_tokens" => 40, "output_tokens" => 20, "tool_calls" => 2}
          }
        }
      }

      assert %{
               "prompt_tokens" => 80,
               "output_tokens" => 30,
               "tool_calls" => 3,
               "tokens" => 110
             } =
               used(fields)
    end
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.LineageTest do
  use ExUnit.Case, async: true

  alias AshAgent.Lineage

  doctest AshAgent.Lineage

  test "an invocation's context names the run, step, tool call and invocation" do
    run = %{id: "6b1e"}
    key = AshAgent.Run.Stepper.invocation_key(run, 3, "call_1")

    assert Lineage.from_context(%{ash_agent: %{invocation_id: "inv-1", invocation_key: key}}) ==
             %{run_id: "6b1e", step_id: "3", tool_call_id: "call_1", invocation_id: "inv-1"}
  end

  test "the ash_agent map itself is accepted" do
    assert %{invocation_id: "inv-1", run_id: "r"} =
             Lineage.from_context(%{invocation_id: "inv-1", invocation_key: "run:r:1:c"})
  end

  test "a tool call id containing colons is kept whole" do
    assert {:ok, %{tool_call_id: "fn:call:9"}} = Lineage.parse_invocation_key("run:r:2:fn:call:9")
  end

  test "an invocation with a key of another form keeps only its id" do
    assert Lineage.from_context(%{ash_agent: %{invocation_id: "inv-2", invocation_key: "ext:9"}}) ==
             %{invocation_id: "inv-2"}

    assert Lineage.from_context(%{
             ash_agent: %{invocation_id: "inv-3", invocation_key: "run:r:1"}
           }) ==
             %{invocation_id: "inv-3"}
  end

  test "a governed read a run makes directly names only the run" do
    assert Lineage.from_context(%{ash_agent: %{run_id: "r-9"}}) == %{run_id: "r-9"}
  end

  test "nil when the action was not called by an agent run" do
    assert Lineage.from_context(%{}) == nil
    assert Lineage.from_context(nil) == nil
    assert Lineage.from_context(%{ash_agent: %{subject: :x}}) == nil
  end

  describe "an invocation's recorded run is the source, not its key" do
    # What the executor hands an action: built from the stored row.
    defp context_of(row) do
      %{ash_agent: AshAgent.Invocation.Executor.context(Map.put(row, :__metadata__, %{}))}
    end

    test "a request whose key only looks like a run's key is not attributed to that run" do
      row = %{
        id: "inv-9",
        invocation_key: "run:victim:1:c",
        lease_epoch: 1,
        run_id: nil,
        step_seq: nil,
        tool_call_id: nil
      }

      assert Lineage.from_context(context_of(row)) == %{invocation_id: "inv-9"}
    end

    test "a run's invocation is attributed from the columns recorded with it" do
      row = %{
        id: "inv-1",
        invocation_key: "run:other:7:zzz",
        lease_epoch: 1,
        run_id: "6b1e",
        step_seq: 3,
        tool_call_id: "call_1"
      }

      assert Lineage.from_context(context_of(row)) ==
               %{run_id: "6b1e", step_id: "3", tool_call_id: "call_1", invocation_id: "inv-1"}
    end
  end

  describe "a malformed context is no lineage" do
    test "ids of a kind that is not an id are left out, never guessed" do
      assert Lineage.from_context(%{ash_agent: %{run_id: %{a: 1}}}) == nil
      assert Lineage.from_context(%{ash_agent: %{run_id: ["x"]}}) == nil
      assert Lineage.from_context(%{ash_agent: %{run_id: ""}}) == nil

      assert Lineage.from_context(%{
               ash_agent: %{invocation_id: nil, invocation_key: "run:r:1:c"}
             }) == nil

      assert Lineage.from_context(%{ash_agent: %{invocation_id: %{}, invocation_key: "x"}}) == nil
    end

    test "a non-map context is nil" do
      assert Lineage.from_context("run:r:1:c") == nil
      assert Lineage.from_context(run_id: "r") == nil
    end

    test "nothing of a tool call's arguments or result is in the value" do
      ctx = %{
        ash_agent: %{
          invocation_id: "i",
          invocation_key: "run:r:1:c",
          args: %{"secret" => "s"},
          result: %{"secret" => "s"},
          lease_token: "tok"
        }
      }

      assert Lineage.from_context(ctx) ==
               %{run_id: "r", step_id: "1", tool_call_id: "c", invocation_id: "i"}
    end
  end
end

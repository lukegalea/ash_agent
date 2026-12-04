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
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.InvocationExecutionContextTest do
  @moduledoc """
  Whether a target is told it is live. A register that refuses a call which does not say so
  (`AshAgent.Test.Register`, as an `ash_operations` operation does) is out of reach of every
  governed call until the host says its invocations pass their mode.
  """
  # async: false because AshAgent.Test.Board is one named ETS table.
  use AshAgent.DataCase, async: false

  alias AshAgent.Invocation.{Executor, Info}
  alias AshAgent.Test.{Board, Delegating, Invocation}

  @enrol "AshAgent.Test.Register.enrol"
  @mode "AshAgent.Test.Register.mode"
  @args %{"licence_number" => "RN-1"}

  setup do
    Board.start!()
    %{nurse: %{id: Ash.UUID.generate()}}
  end

  defp opts, do: [actor: %{id: "machinery"}, tenant: "clinic-a"]

  # `Invocation` leaves the option out; `Delegating.Invocation` sets it.
  defp request!(resource, nurse, target, args, context \\ %{}) do
    resource
    |> Ash.Changeset.for_create(
      :request,
      %{target: target, args: args, invocation_key: "test:#{Ash.UUID.generate()}"},
      actor: nurse,
      tenant: "clinic-a",
      context: context
    )
    |> Ash.create!()
  end

  defp execute(%resource{id: id}), do: Executor.execute(resource, id, opts())
  defp get(%resource{id: id}), do: Ash.get!(resource, id, tenant: "clinic-a", authorize?: false)

  test "nothing is passed unless the host says so" do
    refute Info.pass_execution_context?(Invocation)
    assert Info.pass_execution_context?(Delegating.Invocation)

    for mode <- [:live, :eval, :shadow] do
      row = struct(Invocation, mode: mode)
      assert Map.keys(Executor.action_context(row)) == [:ash_agent]
    end
  end

  test "by default a live call is refused by a target that must be told it is live",
       %{nurse: nurse} do
    row = request!(Invocation, nurse, @enrol, @args)
    assert {row.mode, row.status} == {:live, :ready}

    refute match?({:ok, :succeeded}, execute(row))
    assert get(row).error_code == "execution_context_missing"
    assert Board.calls() == 0
  end

  test "a caller cannot make it live by asking with the context", %{nurse: nurse} do
    row = request!(Invocation, nurse, @enrol, @args, %{execution_context: :live})
    refute match?({:ok, :succeeded}, execute(row))

    given = Executor.execute(Invocation, row.id, [context: %{execution_context: :live}] ++ opts())
    refute match?({:ok, :succeeded}, given)
    assert Board.calls() == 0
  end

  test "a caller cannot make it live with an argument of that name", %{nurse: nurse} do
    row = request!(Invocation, nurse, @enrol, Map.put(@args, "execution_context", "live"))
    assert %{status: :rejected, error_code: "invalid_arguments"} = row
  end

  test "a host that passes it lets a live call reach out", %{nurse: nurse} do
    row = request!(Delegating.Invocation, nurse, @enrol, @args)
    assert {:ok, :succeeded} = execute(row)
    assert Board.notices() == 1
  end

  test "the lookup that settles an unknown outcome is told the same", %{nurse: nurse} do
    for {resource, status, asked?} <- [
          {Delegating.Invocation, :succeeded, false},
          {Invocation, :outcome_unknown, true}
        ] do
      row = request!(resource, nurse, @enrol, @args)
      {:ok, _} = Board.post("RN-1", row.invocation_key)

      row =
        row
        |> Ash.Seed.update!(%{status: :outcome_unknown, attempt_count: 1}, tenant: "clinic-a")

      assert {:ok, _outcome} =
               AshAgent.Invocation.Reconciler.reconcile(resource, row.id, opts())

      settled = get(row)
      assert {settled.status, not is_nil(settled.resolution_requested_at)} == {status, asked?}
    end
  end

  test "an evaluation is told it is one, and its outside calls never run", %{nurse: nurse} do
    for mode <- [:eval, :shadow] do
      read = request!(Delegating.Invocation, nurse, @mode, %{})
      read = Ash.Seed.update!(read, %{mode: mode}, tenant: "clinic-a")
      assert {:ok, :succeeded} = execute(read)
      assert_received {:told, ^mode}

      outside = request!(Delegating.Invocation, nurse, @enrol, @args)
      outside = Ash.Seed.update!(outside, %{mode: mode}, tenant: "clinic-a")
      assert {:ok, :failed} = execute(outside)
      assert get(outside).error_code == "no_fixture"
    end

    assert Board.calls() == 0
  end
end

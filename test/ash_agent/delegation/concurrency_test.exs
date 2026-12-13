# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.ConcurrencyTest do
  @moduledoc """
  Workers on connections of their own, in transactions that commit: the budget, the one child
  of a call, and a cancellation that meets a child starting or ending.
  """

  use ExUnit.Case, async: false

  import AshAgent.Test.Delegating.Helpers

  alias AshAgent.Invocation.{Executor, Reconciler}
  alias AshAgent.Test.Delegating.{Gate, Invocation}
  alias AshAgent.Test.{ExecutionIdentity, Repo, ScriptedModel}
  alias Ecto.Adapters.SQL.Sandbox

  @small %{"prompt_tokens" => 300, "output_tokens" => 300, "tool_calls" => 1}

  setup do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Gate.open()
      Application.delete_env(:ash_agent, :only_own_locks)
      ExecutionIdentity.restore()
      empty!()
      Sandbox.mode(Repo, :manual)
    end)

    %{nurse: clinic!()}
  end

  # Every row a test committed.
  defp empty! do
    %{rows: rows} =
      Repo.query!("""
      SELECT quote_ident(tablename) FROM pg_tables
      WHERE schemaname = 'public' AND tablename <> 'schema_migrations'
      """)

    Repo.query!("TRUNCATE #{Enum.map_join(rows, ", ", &hd/1)} CASCADE")
  end

  # `funs` run at once, each in a process and on a connection of its own.
  defp at_once(funs) do
    funs
    |> Enum.map(fn fun ->
      Task.async(fn ->
        receive do
          :go -> fun.()
        end
      end)
    end)
    |> tap(fn tasks -> Enum.each(tasks, &send(&1.pid, :go)) end)
    |> Task.await_many(30_000)
  end

  # As a person, or a host's job, would: again when another write came first.
  defp cancel(run) do
    case act(run, :request_cancel) do
      {:ok, cancelled} ->
        {:ok, cancelled}

      {:error, error} ->
        if AshAgent.Delegation.Refusal.stale?(error) and
             reload(run).status not in [:completed, :failed, :cancelled],
           do: cancel(run),
           else: {:error, error}
    end
  end

  defp asks!(run, count, input) do
    ScriptedModel.script!([{:tools, for(i <- 1..count, do: delegate("d#{i}", input))}])
    {:ok, :waiting} = step(run)
    calls(run)
  end

  # What every tree must satisfy whatever happened, from the rows alone.
  defp assert_sound(run) do
    run = reload(run)
    children = children(run)

    {live, _ended} =
      Enum.split_with(children, &(&1.status not in [:completed, :failed, :cancelled]))

    held = run.delegated["held"] || %{}
    assert Map.keys(held) |> Enum.sort() == live |> Enum.map(& &1.id) |> Enum.sort()
    assert run.budget_reserved == live |> Enum.map(& &1.budget_limit) |> Enum.sum()
    assert run.budget_reserved == run.budget_holds |> Map.values() |> Enum.sum()

    unspent = run.budget_limit - run.budget_spent
    assert run.budget_reserved * 5 <= unspent * 3
    run
  end

  # A host may lock every write to a run, or leave it to the package's own locks. What follows
  # holds for both.
  for locks <- ["every write is locked", "only the package's locks are there"] do
    describe "the budget, where #{locks}" do
      setup :locks
      @describetag locks: locks

      test "children asked for at once never hold more than is there", %{nurse: nurse} do
        for _round <- 1..3 do
          run = lead!(nurse)

          calls =
            asks!(run, 8, %{"prompt_tokens" => 1000, "output_tokens" => 500, "tool_calls" => 1})

          outcomes = at_once(for call <- calls, do: fn -> execute(call) end)
          started = Enum.count(outcomes, &(&1 == {:ok, :dispatched}))

          # 9,952 tokens are free: three of 1,500 fit, and a fourth would leave the parent less
          # than the 40% it keeps.
          assert started == 3
          assert Enum.count(outcomes, &(&1 == {:ok, :failed})) == 5
          assert assert_sound(run).budget_reserved == 4500

          for call <- calls, row = reload(call), row.status == :failed do
            assert row.error_code =~ "can be given"
          end
        end
      end

      test "tool calls too: the meter with the least left decides", %{nurse: nurse} do
        run = lead!(nurse)
        calls = asks!(run, 8, %{"prompt_tokens" => 1, "output_tokens" => 1, "tool_calls" => 2})
        at_once(for call <- calls, do: fn -> execute(call) end)
        run = assert_sound(run)
        # 20 less the 8 calls just made leaves 12; what the parent keeps of it is 5.
        held = run.delegated["held"] |> Map.values() |> Enum.sum_by(& &1["tool_calls"])
        assert held == 6
      end

      test "children ending while others start lose nothing and charge everyone once", %{
        nurse: nurse
      } do
        for _round <- 1..3 do
          run = lead!(nurse)
          calls = asks!(run, 6, @small)
          {first, rest} = Enum.split(calls, 3)
          for call <- first, do: {:ok, :dispatched} = execute(call)

          for child <- children(run),
              do: set!(child, budget_spent: 100, prompt_tokens_used: 90, output_tokens_used: 10)

          ends = for child <- children(run), do: fn -> cancel(child) end
          starts = for call <- rest, do: fn -> execute(call) end
          outcomes = at_once(Enum.shuffle(ends ++ starts))
          refute Enum.any?(outcomes, &match?({:error, _}, &1))

          run = assert_sound(run)
          assert run.budget_spent == 48 + 300
          assert run.delegated["spent"]["prompt_tokens"] == 270
          assert length(children(run)) == 6
        end
      end

      test "children reporting at once are all heard, and no model is called twice", %{
        nurse: nurse
      } do
        for _round <- 1..3 do
          run = lead!(nurse)
          calls = asks!(run, 4, @small)
          for call <- calls, do: {:ok, :dispatched} = execute(call)
          ScriptedModel.script!(List.duplicate({:text, "x"}, 4) ++ List.duplicate(report(), 4))
          for child <- children(run), do: {:ok, :queued} = step(child)

          outcomes = at_once(for child <- children(run), do: fn -> step(child) end)
          assert outcomes == List.duplicate({:ok, :completed}, 4)
          assert length(ScriptedModel.requests()) == 8
          assert Enum.all?(calls, &(reload(&1).status == :succeeded))
          assert assert_sound(run).budget_spent == 48 + 4 * 96
        end
      end

      test "children out of time at once all end at their claims", %{nurse: nurse} do
        for _round <- 1..3 do
          run = lead!(nurse)
          for call <- asks!(run, 4, @small), do: {:ok, :dispatched} = execute(call)
          for child <- children(run), do: set!(child, deadline_at: past())
          outcomes = at_once(for child <- children(run), do: fn -> step(child) end)
          assert outcomes == List.duplicate({:ok, :failed}, 4)
          assert assert_sound(run).budget_reserved == 0
        end
      end

      test "children that write stay one at a time", %{nurse: nurse} do
        run = lead!(nurse)
        calls = asks!(run, 5, Map.put(@small, "tools", ["credential_check_record"]))
        outcomes = at_once(for call <- calls, do: fn -> execute(call) end)
        assert Enum.count(outcomes, &(&1 == {:ok, :dispatched})) == 1
        assert length(children(run)) == 1
        assert_sound(run)
      end
    end

    describe "one call, one child, where #{locks}" do
      setup :locks
      @describetag locks: locks

      test "however many workers run it", %{nurse: nurse} do
        run = lead!(nurse)
        [call] = asks!(run, 1, @small)
        outcomes = at_once(for _worker <- 1..8, do: fn -> execute(call) end)
        assert Enum.count(outcomes, &(&1 == {:ok, :dispatched})) == 1
        assert Enum.count(outcomes, &(&1 == {:ok, :skipped})) == 7
        assert length(children(run)) == 1
        assert_sound(run)
      end

      test "when a second worker takes over from a slow first", %{nurse: nurse} do
        run = lead!(nurse)
        [call] = asks!(run, 1, @small)
        {:ok, slow} = Executor.claim(call, opts(), lease_for: 0)

        # The first has written its child, and has not committed, when its lease is taken over.
        Gate.hold(:starting)
        first = Task.async(fn -> Executor.run_claimed(slow, opts()) end)
        assert_receive {:held, worker}, 5_000

        second =
          Task.async(fn ->
            {:ok, _ready} = Reconciler.reconcile(Invocation, call.id, opts())
            execute(call)
          end)

        refute Task.yield(second, 300)
        send(worker, :go)
        outcomes = Task.await_many([first, second], 10_000)

        assert Enum.count(outcomes, &(&1 == {:ok, :dispatched})) == 1
        assert [_one] = children(run)
        assert reload(call).status == :dispatched
        assert reload(call).effect_ref == child(run).id
        assert_sound(run)
      end

      test "when the step that asked is replayed", %{nurse: nurse} do
        run = lead!(nurse)
        [call] = asks!(run, 1, @small)
        at_once([fn -> execute(call) end | for(_worker <- 1..4, do: fn -> step(run) end)])
        assert [_one] = calls(run)
        assert [_one] = children(run)
      end
    end

    describe "cancelling, where #{locks}" do
      setup :locks
      @describetag locks: locks

      test "waits for a child that is starting, and cancels it", %{nurse: nurse} do
        run = lead!(nurse)
        [call] = asks!(run, 1, @small)
        Gate.hold(:starting)
        starting = Task.async(fn -> execute(call) end)
        assert_receive {:held, worker}, 5_000

        cancelling = Task.async(fn -> cancel(run) end)
        refute Task.yield(cancelling, 300)
        send(worker, :go)

        assert {:ok, :dispatched} = Task.await(starting)
        assert {:ok, _cancelled} = Task.await(cancelling)
        assert child(run).status == :cancelled
        assert reload(call).status == :failed
        assert_sound(run)
      end

      test "waits for a delegation that is being claimed, at the first time of asking", %{
        nurse: nurse
      } do
        run = lead!(nurse)
        [first, second] = asks!(run, 2, @small)
        test = self()

        claiming =
          Task.async(fn ->
            Repo.transaction(fn ->
              {:ok, claimed} = Executor.claim(first, opts())
              send(test, :claimed)

              receive do
                :go -> claimed
              end
            end)
          end)

        assert_receive :claimed, 5_000
        cancelling = Task.async(fn -> act(run, :request_cancel) end)
        refute Task.yield(cancelling, 300)
        send(claiming.pid, :go)

        assert {:ok, claimed} = Task.await(claiming)
        assert {:ok, %{status: :cancelled}} = Task.await(cancelling)
        assert reload(second).status == :cancelled
        refute Executor.run_claimed(claimed, opts()) == {:ok, :dispatched}
        assert children(run) == []
      end

      test "half way through, lets no other child start", %{nurse: nurse} do
        run = lead!(nurse)
        [first, second] = asks!(run, 2, @small)
        {:ok, :dispatched} = execute(first)
        # It is past the claim, so cancelling the call itself does not stop it.
        {:ok, claimed} = Executor.claim(second, opts())

        Gate.hold(:settling)
        cancelling = Task.async(fn -> cancel(run) end)
        assert_receive {:held, worker}, 5_000
        starting = Task.async(fn -> Executor.run_claimed(claimed, opts()) end)
        refute Task.yield(starting, 300)
        send(worker, :go)

        assert {:ok, _cancelled} = Task.await(cancelling)
        refute Task.await(starting) == {:ok, :dispatched}
        assert Enum.map(children(run), & &1.status) == [:cancelled]
        assert_sound(run)
      end

      test "at any moment, leaves no child at work", %{nurse: nurse} do
        for round <- 1..15 do
          run = lead!(nurse)
          calls = asks!(run, 3, @small)

          {:ok, _} =
            [
              fn ->
                Process.sleep(rem(round, 5) * 4)
                cancel(run)
              end
              | for(call <- calls, do: fn -> execute(call) end)
            ]
            |> at_once()
            |> hd()

          assert reload(run).status == :cancelled
          assert Enum.all?(children(run), &(&1.status == :cancelled))
          assert Enum.all?(calls, &(reload(&1).status not in [:ready, :dispatched]))
          assert assert_sound(run).budget_reserved == 0
        end
      end

      test "and a child ending by itself at that moment both finish", %{nurse: nurse} do
        for _round <- 1..15 do
          run = lead!(nurse)
          calls = asks!(run, 3, @small)
          for call <- calls, do: {:ok, :dispatched} = execute(call)
          for child <- children(run), do: set!(child, budget_spent: 600)

          outcomes =
            at_once([
              fn -> cancel(run) end | for(child <- children(run), do: fn -> step(child) end)
            ])

          assert {:ok, _cancelled} = hd(outcomes)
          for outcome <- tl(outcomes), do: assert({:ok, _} = outcome)
          assert Enum.all?(children(run), &(&1.status in [:cancelled, :failed]))
          assert Enum.all?(calls, &(reload(&1).status == :failed))
          run = assert_sound(run)
          assert run.budget_spent == 48 + 1800
        end
      end
    end
  end

  defp locks(%{locks: locks}) do
    own? = locks == "only the package's locks are there"
    Application.put_env(:ash_agent, :only_own_locks, own?)
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ReadingsTest do
  @moduledoc """
  What each fact means is tested in `AshAgent.Run.ReadingTest`. Here it is that the facts are
  the recorded ones, that a reader learns nothing they may not read, and that the cost does not
  grow with the tree.
  """

  use AshAgent.DataCase, async: false

  alias AshAgent.Run.Readings
  alias AshAgent.Test.Readings.{Invocation, Run, Step, Task}

  @member %{id: "0193a000-0000-7000-8000-0000000000aa", role: :member}
  @admin %{id: "0193a000-0000-7000-8000-0000000000bb", role: :admin}

  defp read(run, actor, opts \\ []) do
    ids = List.wrap(run) |> Enum.map(& &1.id)

    {:ok, readings} =
      Readings.read(
        ids,
        Keyword.merge(
          [run: Run, step: Step, invocation: Invocation, actor: actor],
          opts
        )
      )

    if is_list(run), do: readings, else: readings[run.id]
  end

  defp codes(reading), do: Enum.map(reading.reasons, & &1.code)
  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds)

  defp run!(attrs \\ %{}) do
    Ash.Seed.seed!(
      Run,
      Map.merge(
        %{
          run_key: "r-#{System.unique_integer([:positive])}",
          agent_key: "writer",
          agent_version_id: Ash.UUID.generate(),
          status: :queued,
          step_seq: 0,
          created_on: ago(600),
          modified_on: ago(600)
        },
        attrs
      )
    )
  end

  defp turn!(run, seq, at) do
    Ash.Seed.seed!(Step, %{
      run_id: run.id,
      seq: seq,
      role: :assistant,
      content: %{},
      created_on: at,
      modified_on: at
    })
  end

  defp call!(run, attrs) do
    Ash.Seed.seed!(
      Invocation,
      Map.merge(
        %{
          run_id: run.id,
          invocation_key: "c-#{System.unique_integer([:positive])}",
          kind: :tool_call,
          mode: :live,
          target: "Some.action",
          status: :succeeded,
          created_on: ago(300),
          modified_on: ago(300)
        },
        attrs
      )
    )
  end

  describe "a run alone" do
    test "one that took a turn lately is moving" do
      run = run!(%{step_seq: 1, status: :queued, modified_on: ago(10)})
      turn!(run, 1, ago(10))

      reading = read(run, @member)
      assert reading.run_id == run.id
      assert reading.agent_key == "writer"
      assert reading.last_progress.kind == :turn
    end

    test "one whose lease ran out and was not taken back is stalled" do
      run =
        run!(%{step_seq: 1, status: :running, lease_expires_at: ago(900), modified_on: ago(900)})

      turn!(run, 1, ago(900))

      reading = read(run, @member)
      assert reading.reading == :stalled
      assert :lease_expired in codes(reading)
    end

    test "a limit given is the limit used" do
      run =
        run!(%{step_seq: 1, status: :running, lease_expires_at: ago(100), modified_on: ago(100)})

      turn!(run, 1, ago(100))

      assert read(run, @member, limits: [recovery: 60]).reading == :stalled
      refute read(run, @member, limits: [recovery: 600]).reading == :stalled
    end

    test "a run that cannot be read has no entry" do
      run = run!(%{visible?: false})

      assert {:ok, readings} =
               Readings.read([run.id],
                 run: Run,
                 step: Step,
                 invocation: Invocation,
                 actor: @member
               )

      assert readings == %{}
    end
  end

  describe "what the reader may not read" do
    test "a journal with entries and no turn the reader can read is not known" do
      run = run!(%{step_seq: 2, modified_on: ago(10)})

      assert {:ok, readings} =
               Readings.read([run.id],
                 run: Run,
                 step: Step,
                 invocation: Invocation,
                 actor: @member,
                 now: DateTime.utc_now()
               )

      assert %{reading: :not_known} = readings[run.id]
    end

    test "calls the reader may not read make the run not known, unless they were made for them" do
      run = run!(%{step_seq: 1, modified_on: ago(10)})
      turn!(run, 1, ago(10))
      call!(run, %{status: :ready, owner_id: @admin.id})

      assert read(run, @member).reading == :not_known
      refute read(run, @admin).reading == :not_known

      mine = run!(%{step_seq: 1, modified_on: ago(10)})
      turn!(mine, 1, ago(10))
      call!(mine, %{status: :ready, owner_id: @member.id})

      refute read(mine, @member).reading == :not_known
    end
  end

  describe "a tree" do
    test "a child is read beside its parent, and a pause above it reaches it" do
      parent = run!(%{step_seq: 1, paused_at: ago(30), modified_on: ago(30)})
      turn!(parent, 1, ago(30))

      child =
        run!(%{
          step_seq: 1,
          parent_run_id: parent.id,
          root_run_id: parent.id,
          modified_on: ago(10)
        })

      turn!(child, 1, ago(10))

      reading = read(parent, @admin)
      assert reading.reading == :paused
      assert [%{run_id: id}] = reading.children
      assert id == child.id

      below = read(child, @admin)
      assert below.reading == :paused
      assert :paused_above in codes(below)
    end

    test "a parent that waits on a stalled child names it" do
      parent = run!(%{step_seq: 1, status: :waiting, modified_on: ago(10)})
      turn!(parent, 1, ago(10))

      child =
        run!(%{
          step_seq: 1,
          parent_run_id: parent.id,
          root_run_id: parent.id,
          lease_expires_at: ago(900),
          modified_on: ago(900)
        })

      turn!(child, 1, ago(900))

      call!(parent, %{
        status: :dispatched,
        effect_system: "ash_agent.run",
        effect_ref: child.id
      })

      reading = read(parent, @admin)
      assert child.id in reading.stuck
    end
  end

  describe "what a person decided" do
    test "a call waiting on a task read through the host's relationship" do
      run = run!(%{step_seq: 1, status: :waiting, blocked_on: :tools, modified_on: ago(10)})
      turn!(run, 1, ago(10))
      decided = ago(20)

      task = Ash.Seed.seed!(Task, %{status: :completed, updated_at: decided})
      call!(run, %{status: :awaiting_approval, approval_task_id: task.id, modified_on: ago(100)})

      tasks = %{awaiting_approval: {:approval_task, [:completed, :cancelled]}}

      with_tasks = read(run, @admin, tasks: tasks)
      without = read(run, @admin)

      assert :decided_not_applied in codes(with_tasks)
      refute :decided_not_applied in codes(without)
    end
  end

  describe "what it costs" do
    setup do
      ref = make_ref()
      test = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:ash_agent, :test, :repo, :query],
        fn _event, _measure, _meta, _cfg -> send(test, {ref, :query}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)
      %{ref: ref}
    end

    defp queries(ref, n \\ 0) do
      receive do
        {^ref, :query} -> queries(ref, n + 1)
      after
        0 -> n
      end
    end

    test "the number of queries does not grow with the runs", %{ref: ref} do
      make = fn ->
        parent = run!(%{step_seq: 1, modified_on: ago(10)})
        turn!(parent, 1, ago(10))

        child =
          run!(%{
            step_seq: 1,
            parent_run_id: parent.id,
            root_run_id: parent.id,
            modified_on: ago(10)
          })

        turn!(child, 1, ago(10))
        call!(child, %{status: :ready})
        parent
      end

      one = make.()
      queries(ref)
      read([one], @admin)
      few = queries(ref)

      many = for _ <- 1..4, do: make.()
      queries(ref)
      read(many, @admin)
      lots = queries(ref)

      assert few == lots
      assert few > 0
    end
  end
end

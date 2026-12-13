# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.LockOrderTest do
  @moduledoc """
  A run being cancelled, and a worker that claims or completes one of its calls at that moment,
  on connections of their own: on a host that takes no lock but the package's, and on one that
  takes a lock of its own with every write (`AshAgent.Test.Audited`). The runs here do not
  delegate; `AshAgent.Delegation.ConcurrencyTest` is about those that do.
  """

  use AshAgent.CommittedCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.{Executor, Reconciler}
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Audited, CredentialCheck, Domain, ExecutionIdentity}
  alias AshAgent.Test.{Invocation, Run, ScriptedModel}

  @agent "clinic.check_reader"
  @record "AshAgent.Test.CredentialCheck.record"
  @notify "AshAgent.Test.CredentialCheck.notify_board"

  setup context do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    if context[:audited], do: Audited.on()
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]
  defp get(row), do: Domain.get_invocation!(row.id)
  defp cancel(run), do: Domain.request_run_cancel(run, machinery())

  # A run that waits for two calls.
  defp waiting_run!(nurse) do
    call = fn id, licence ->
      {id, "credential_check_record",
       %{"input" => %{"licence_number" => licence, "clinician_name" => "SYNTHETIC Dana Reyes"}}}
    end

    licence = "RN-#{System.unique_integer([:positive])}"
    ScriptedModel.script!([{:tools, [call.("a", licence), call.("b", licence <> "-B")]}])
    run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)
    {:ok, :waiting} = Stepper.step(Run, run.id, machinery())

    [first, second] =
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(invocation_key: :asc)
      |> Ash.read!()

    {Domain.get_run!(run.id), first, second}
  end

  # Runs `fun` in a transaction that stays open until `release/1`.
  defp open(fun) do
    test = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          result = fun.()
          send(test, :written)

          receive do
            :go -> result
          end
        end)
      end)

    assert_receive :written, 5_000
    task
  end

  defp release(task) do
    send(task.pid, :go)
    Task.await(task)
  end

  for audited <- [false, true] do
    describe "cancelling a run, #{if audited, do: "where every write takes a lock", else: "with the package's own locks"}" do
      @describetag audited: audited

      test "while a worker claims one of its calls: the call is asked to cancel, the rest are",
           %{nurse: nurse} do
        {run, first, second} = waiting_run!(nurse)
        claiming = open(fn -> Executor.claim(first, machinery()) end)
        cancelling = Task.async(fn -> cancel(run) end)
        refute Task.yield(cancelling, 300)

        assert {:ok, {:ok, claimed}} = release(claiming)
        assert {:ok, %{status: :cancelled}} = Task.await(cancelling)
        assert Domain.get_run!(run.id).status == :cancelled
        assert %{status: :executing, cancel_requested_at: %DateTime{}} = get(first)
        assert get(second).status == :cancelled

        # What the worker had started, it records.
        assert {:ok, :succeeded} = Executor.run_claimed(claimed, machinery())
      end

      test "while a worker completes one of its calls: what ran stays", %{nurse: nurse} do
        {run, first, second} = waiting_run!(nurse)
        {:ok, claimed} = Executor.claim(first, machinery())
        completing = open(fn -> Executor.run_claimed(claimed, machinery()) end)
        cancelling = Task.async(fn -> cancel(run) end)
        refute Task.yield(cancelling, 300)

        assert {:ok, {:ok, :succeeded}} = release(completing)
        assert {:ok, %{status: :cancelled}} = Task.await(cancelling)
        assert %{status: :succeeded, cancel_requested_at: nil} = get(first)
        assert get(second).status == :cancelled
      end

      test "before a worker claims one of its calls: the worker finds nothing to do", %{
        nurse: nurse
      } do
        {run, first, _second} = waiting_run!(nurse)
        cancelling = open(fn -> cancel(run) end)
        claiming = Task.async(fn -> Executor.claim(first, machinery()) end)
        refute Task.yield(claiming, 300)

        assert {:ok, {:ok, %{status: :cancelled}}} = release(cancelling)
        assert Task.await(claiming) == {:error, :not_claimable}
        assert get(first).status == :cancelled
      end

      test "at any moment, leaves no call waiting", %{nurse: nurse} do
        for round <- 1..15 do
          {run, first, second} = waiting_run!(nurse)

          [cancelled | _worked] =
            at_once([
              fn ->
                Process.sleep(rem(round, 5) * 3)
                cancel(run)
              end
              | for(
                  call <- [first, second],
                  do: fn -> Executor.execute(Invocation, call.id, machinery()) end
                )
            ])

          assert {:ok, %{status: :cancelled}} = cancelled

          statuses = Enum.map([first, second], &get(&1).status)
          assert statuses -- [:cancelled, :cancelled, :succeeded, :succeeded] == []
        end
      end
    end
  end

  describe "a worker's completion and another write of the same call, where every write takes a lock" do
    @describetag audited: true

    defp claimed!(nurse, target) do
      row =
        Domain.invoke!(target, %{"licence_number" => "RN-9"}, %{key: Ash.UUID.generate()},
          actor: nurse
        )

      {:ok, claimed} = Executor.claim(row, machinery(), lease_for: 0)
      claimed
    end

    defp ask(row), do: fn -> row |> get() |> Domain.request_cancel(machinery()) end
    defp complete(claimed), do: fn -> Executor.run_claimed(claimed, machinery()) end
    defp checks, do: Ash.read!(CredentialCheck, authorize?: false)

    for target <- [@notify, @record] do
      test "asked to cancel first, #{target} still records what it did, once", %{nurse: nurse} do
        claimed = claimed!(nurse, unquote(target))
        [asked, completed] = in_turn([ask(claimed), complete(claimed)])

        assert {:ok, %{status: :executing}} = asked
        assert {:ok, :succeeded} = completed
        assert %{status: :succeeded, cancel_requested_at: %DateTime{}} = get(claimed)
        assert length(checks()) == if(unquote(target) == @record, do: 1, else: 0)
      end

      test "completed first, #{target} is finished, and the cancellation is refused", %{
        nurse: nurse
      } do
        claimed = claimed!(nurse, unquote(target))
        [completed, asked] = in_turn([complete(claimed), ask(claimed)])

        assert {:ok, :succeeded} = completed
        assert {:error, _finished} = asked
        assert %{status: :succeeded, cancel_requested_at: nil} = get(claimed)
      end

      test "a lease #{target} lost first is lost: it records nothing", %{nurse: nurse} do
        claimed = claimed!(nurse, unquote(target))
        take = fn -> Reconciler.reconcile(Invocation, claimed.id, machinery()) end
        [taken, completed] = in_turn([take, complete(claimed)])

        assert {:ok, outcome} = taken
        assert outcome in [:requeued, :resolution_requested]
        assert completed == {:ok, :superseded}
        assert checks() == []
        refute get(claimed).status == :succeeded
      end
    end
  end
end

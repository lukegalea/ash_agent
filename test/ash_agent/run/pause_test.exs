# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.PauseTest do
  @moduledoc """
  Pausing a run: who may not, when it is refused, and that a paused run claims no step,
  whatever finds it. The last tests are of what a pause leaves alone.
  """

  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias AshAgent.Invocation.Executor
  alias AshAgent.Mission.NotAPerson
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Invocation}
  alias AshAgent.Test.{Run, ScriptedModel}

  @agent "clinic.check_reader"
  @record "credential_check_record"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)

    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])

    run = Domain.start_run!(@agent, "SYNTHETIC: what is missing for RN-1?", actor: nurse)
    %{nurse: nurse, run: run}
  end

  defp machinery, do: [actor: %{id: "machinery"}]
  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)
  defp pause!(run, who), do: Domain.pause_run!(reload(run), actor: who)
  defp resume!(run, who), do: Domain.resume_run!(reload(run), actor: who)
  defp needs_step?(run), do: Ash.load!(reload(run), :needs_step).needs_step

  defp call(id),
    do:
      {id, @record,
       %{"input" => %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}}}

  defp invocation(run) do
    require Ash.Query
    Invocation |> Ash.Query.filter(run_id == ^run.id) |> Ash.read_one!()
  end

  defp set!(run, values) do
    {1, _} =
      Repo.update_all(from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: values
      )
  end

  describe "who may" do
    test "an automation may do neither, nor may a person from inside an agent's work", %{
      nurse: nurse,
      run: run
    } do
      from_inside = [
        [actor: %{automation: "reader", for: nurse, agent: @agent}],
        [actor: nurse, context: %{ash_agent: %{run_id: run.id}}],
        [actor: nurse, context: %{ash_agent: %{invocation_id: Ash.UUID.generate()}}]
      ]

      for opts <- from_inside do
        assert {:error, %Ash.Error.Forbidden{errors: [%NotAPerson{act: "pause a run"}]}} =
                 Domain.pause_run(run, opts)
      end

      paused = pause!(run, nurse)

      for opts <- from_inside do
        assert {:error, %Ash.Error.Forbidden{errors: [%NotAPerson{act: "resume a run"}]}} =
                 Domain.resume_run(paused, opts)
      end

      assert reload(run).paused_at == paused.paused_at
    end

    test "someone the host does not know is refused", %{run: run} do
      assert {:error, %Ash.Error.Forbidden{}} = Domain.pause_run(run, actor: %{name: "nobody"})
      assert reload(run).paused_at == nil
    end
  end

  describe "refused, and nothing changes" do
    test "pausing twice: the first pause stands", %{nurse: nurse, run: run} do
      first = pause!(run, nurse)

      assert {:error, %Ash.Error.Invalid{} = error} = Domain.pause_run(first, actor: nurse)
      assert Exception.message(error) =~ "the run is paused already"
      assert reload(run).paused_at == first.paused_at
    end

    test "resuming a run that is not paused", %{nurse: nurse, run: run} do
      assert {:error, %Ash.Error.Invalid{} = error} = Domain.resume_run(run, actor: nurse)
      assert Exception.message(error) =~ "the run is not paused"
    end

    test "either on a finished run", %{nurse: nurse, run: run} do
      assert {:ok, :completed} = step(run)

      for act <- [&Domain.pause_run/2, &Domain.resume_run/2] do
        assert {:error, %Ash.Error.Invalid{} = error} = act.(reload(run), actor: nurse)
        assert Exception.message(error) =~ "the run is completed; only an unfinished run"
      end
    end

    test "an act decided on a run that has moved on", %{nurse: nurse, run: run} do
      first = pause!(run, nurse)

      # Two people pause from one reading, and one resumes from before the other did.
      assert {:error, %Ash.Error.Invalid{}} = Domain.pause_run(run, actor: nurse)
      resume!(run, nurse)
      assert {:error, %Ash.Error.Invalid{}} = Domain.resume_run(first, actor: nurse)

      # The act's own filter says so too, on a host with no lock on its rows.
      stale = %{pause!(run, nurse) | paused_at: nil}
      assert {:error, %Ash.Error.Invalid{}} = Domain.pause_run(stale, actor: nurse)
    end
  end

  describe "a paused run claims no step" do
    test "when its job runs, and it goes on from there once resumed", %{nurse: nurse, run: run} do
      pause!(run, nurse)

      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)
      assert ScriptedModel.requests() == []
      assert %{status: :queued, lease_epoch: 0} = reload(run)

      assert %{paused_at: nil, status: :queued} = resume!(run, nurse)
      assert {:ok, :completed} = step(run)
    end

    test "when a worker found it before the pause and claims after", %{nurse: nurse, run: run} do
      {:ok, found} = Stepper.due(Run, run.id, machinery())
      paused = pause!(run, nurse)

      assert {:error, :not_claimable} = Stepper.claim(found, machinery())

      # And on the claim's own filter alone: nothing else about this reading is stale.
      assert {:error, :not_claimable} =
               Stepper.claim(%{paused | paused_at: nil}, machinery())

      assert %{status: :queued, lease_epoch: 0} = reload(run)
    end

    test "when its worker died and its lease ran out", %{nurse: nurse, run: run} do
      {:ok, _claimed} = Stepper.claim(run, machinery())
      pause!(run, nurse)
      set!(run, lease_expires_at: DateTime.add(DateTime.utc_now(), -60, :second))

      assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)

      resume!(run, nurse)
      assert {:ok, :completed} = step(run)
    end

    test "when a tool call it waited for finishes", %{nurse: nurse, run: run} do
      ScriptedModel.script!([{:tools, [call("call_a")]}, {:text, ~s({"missing": 0})}])
      assert {:ok, :waiting} = step(run)
      pause!(run, nurse)

      # The call itself is not held: it was asked for before the pause.
      assert {:ok, :succeeded} = Executor.execute(Invocation, invocation(run).id, machinery())

      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)
      assert length(ScriptedModel.requests()) == 1

      resume!(run, nurse)
      assert {:ok, :completed} = step(run)
    end

    test "when its budget is raised", %{nurse: nurse, run: run} do
      set!(run, status: "waiting", blocked_on: "budget", budget_limit: 1, budget_spent: 1)
      pause!(run, nurse)

      assert %{status: :queued} = Domain.extend_run!(reload(run), 5_000, machinery())
      assert {:ok, :skipped} = step(run)
    end

    test "past its deadline, which a pause does not move", %{nurse: nurse, run: run} do
      pause!(run, nurse)
      set!(run, deadline_at: DateTime.add(DateTime.utc_now(), -60, :second))

      assert {:ok, :skipped} = step(run)
      assert %{status: :queued} = reload(run)

      resume!(run, nurse)
      assert {:ok, :failed} = step(run)
      assert %{failure_class: :timeout, error_code: "deadline_passed"} = reload(run)
      assert ScriptedModel.requests() == []
    end
  end

  describe "what a pause leaves alone" do
    test "the step it is taking is finished once, and the next one waits", %{
      nurse: nurse,
      run: run
    } do
      ScriptedModel.script!([
        {:during, fn -> pause!(run, nurse) end, {:tools, [call("call_a")]}},
        {:text, ~s({"missing": 0})}
      ])

      assert {:ok, :waiting} = step(run)

      # Recorded, on a host where every write to a row moves its lock.
      assert %{paused_at: %DateTime{}, status: :waiting, step_count: 1} = reload(run)
      assert {:ok, :succeeded} = Executor.execute(Invocation, invocation(run).id, machinery())
      assert {:ok, :skipped} = step(run)

      resume!(run, nurse)
      assert {:ok, :completed} = step(run)
      assert length(ScriptedModel.requests()) == 2
    end

    test "with no token budget to settle in between, the step's record still lands", %{
      nurse: nurse,
      run: run
    } do
      set!(run, budget_limit: nil)

      ScriptedModel.script!([
        {:during, fn -> pause!(run, nurse) end, {:text, ~s({"missing": 0})}}
      ])

      assert {:ok, :completed} = step(run)
      assert %{status: :completed, output: %{"value" => %{"missing" => 0}}} = reload(run)
    end

    test "a step whose lease another worker took still records nothing", %{run: run} do
      set!(run, budget_limit: nil)

      ScriptedModel.script!([
        {:during,
         fn ->
           set!(run, lease_expires_at: DateTime.add(DateTime.utc_now(), -60, :second))

           {:ok, _} =
             run |> reload() |> Domain.recover_run!(machinery()) |> Stepper.claim(machinery())
         end, {:text, ~s({"missing": 0})}}
      ])

      assert {:ok, :superseded} = step(run)
      assert %{status: :running, output: nil, step_count: 0} = reload(run)
    end

    test "it can be cancelled", %{nurse: nurse, run: run} do
      pause!(run, nurse)
      assert %{status: :cancelled} = Domain.request_run_cancel!(reload(run), actor: nurse)
      assert {:error, %Ash.Error.Invalid{}} = Domain.resume_run(reload(run), actor: nurse)
    end
  end
end

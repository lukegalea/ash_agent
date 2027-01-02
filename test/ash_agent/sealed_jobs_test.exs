# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.SealedJobsTest do
  @moduledoc """
  The package's triggers on a host that encrypts content (`AshAgent.Test.Sealed.Run`), run as
  jobs: an error is named by its type, and a job is retried and given up as on any host.
  """

  # Serial: the scripted model is one named process.
  use AshAgent.DataCase, async: false

  alias AshAgent.Run.Budget
  alias AshAgent.Sealed
  alias AshAgent.Test.{Board, Domain, ExecutionIdentity, Repo, ScriptedModel}
  alias AshAgent.Test.Sealed.{Agents, Invocation, Run, Vault}

  @agent "clinic.sealed_reader"
  @named "AshAgent.Sealed.Error"

  setup do
    on_exit(fn ->
      Vault.restore()
      ExecutionIdentity.restore()
    end)

    Vault.style(:vault)
    ScriptedModel.script!([{:text, ~s({"missing": "CANARY"})}])
    Board.start!()

    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    version = Agents.Reader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    ExecutionIdentity.grant_start(nurse.id, version.key)
    %{nurse: nurse}
  end

  defp start!(nurse) do
    Domain.start_sealed_run!(@agent, "SYNTHETIC CANARY", %{variables: %{"ward" => "CANARY"}},
      actor: nurse
    )
  end

  defp post_notice!(nurse) do
    Invocation
    |> Ash.ActionInput.for_action(
      :invoke,
      %{
        target: "AshAgent.Test.CredentialCheck.post_notice",
        args: %{licence_number: "RN-CANARY"},
        key: "sealed-job"
      },
      actor: nurse
    )
    |> Ash.run_action!()
  end

  # The database refuses an update of `table` that meets `condition`, quoting content.
  defp refuse!(table, condition) do
    Repo.query!("""
    CREATE FUNCTION refuse_sealed() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'refused: CANARY' USING ERRCODE = '22P05';
    END $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_sealed BEFORE UPDATE ON #{table}
    FOR EACH ROW WHEN (#{condition}) EXECUTE FUNCTION refuse_sealed()
    """)
  end

  # Runs the waiting jobs, those to be tried again too when `again?`.
  defp drain(again? \\ false) do
    {result, log} =
      ExUnit.CaptureLog.with_log(fn ->
        Oban.drain_queue(queue: :sealed, with_scheduled: again?)
      end)

    refute log =~ "CANARY"
    %{rows: jobs} = Repo.query!("SELECT to_jsonb(j)::text FROM oban_jobs j")
    refute inspect(jobs, limit: :infinity, printable_limit: :infinity) =~ "CANARY"
    {result, log, Enum.join(List.flatten(jobs))}
  end

  describe "an error of a trigger is named by its type" do
    test "when a step cannot claim its run", %{nurse: nurse} do
      start!(nurse)
      refuse!("sealed_runs", "NEW.status = 'running'")
      assert {%{failure: 1, success: 0}, log, jobs} = drain()
      assert log =~ @named and log =~ "Ash.Error.Unknown"
      assert jobs =~ @named
    end

    test "when a step cannot write how it ended", %{nurse: nurse} do
      start!(nurse)
      refuse!("sealed_runs", "NEW.status IN ('completed', 'failed')")
      assert {%{failure: 1}, log, jobs} = drain()
      assert log =~ @named and jobs =~ @named
    end

    test "when a call cannot write how it ended", %{nurse: nurse} do
      post_notice!(nurse)
      refuse!("sealed_invocations", "NEW.status IN ('succeeded', 'failed')")
      assert {%{failure: 1}, log, jobs} = drain()
      assert log =~ @named and jobs =~ @named
    end

    test "when a run cannot be recovered", %{nurse: nurse} do
      run = start!(nurse)
      Repo.query!("DELETE FROM oban_jobs")
      past = DateTime.add(DateTime.utc_now(), -60)
      run = Ash.Seed.update!(run, %{status: :running, lease_expires_at: past})
      AshOban.run_trigger(run, :recover)
      refuse!("sealed_runs", "NEW.status = 'queued'")
      assert {%{failure: 1}, log, jobs} = drain()
      assert log =~ @named and jobs =~ @named
    end

    test "when a call cannot be reconciled", %{nurse: nurse} do
      call = post_notice!(nurse)
      Repo.query!("DELETE FROM oban_jobs")
      past = DateTime.add(DateTime.utc_now(), -60)
      call = Ash.Seed.update!(call, %{status: :executing, lease_expires_at: past})
      AshOban.run_trigger(call, :reconcile)
      refuse!("sealed_invocations", "NEW.status <> 'executing'")
      assert {%{failure: 1}, log, jobs} = drain()
      assert log =~ @named and jobs =~ @named
    end
  end

  describe "a job" do
    test "is tried again, and given up through on_error", %{nurse: nurse} do
      start!(nurse)
      refuse!("sealed_runs", "NEW.status = 'running'")

      assert {%{failure: 1}, _log, jobs} = drain()
      assert jobs =~ ~s("state": "retryable")
      refute_received {:gave_up, _error}

      assert {%{failure: 0, success: 1}, _log, _jobs} = drain(true)
      assert_received {:gave_up, error}
      refute inspect(error, structs: false, limit: :infinity) =~ "CANARY"
    end

    test "whose run moved on ends without a failure", %{nurse: nurse} do
      run = start!(nurse)
      Repo.query!("DELETE FROM oban_jobs")
      future = DateTime.add(DateTime.utc_now(), 60)
      run = Ash.Seed.update!(run, %{status: :running, lease_expires_at: future})
      AshOban.run_trigger(run, :recover)
      assert {%{failure: 0}, _log, _jobs} = drain()
    end
  end

  describe "reported/2" do
    defp class(errors), do: Ash.Error.to_error_class(errors)

    test "leaves what ash_oban looks for" do
      stale = Ash.Error.Changes.StaleRecord.exception(resource: Run, filter: nil)

      for error <- [
            stale,
            AshOban.Errors.SnoozeJob.exception(snooze_for: 60),
            AshOban.Errors.CancelJob.exception(reason: :gone),
            AshOban.Errors.TriggerNoLongerApplies.exception([])
          ] do
        for kept <- [error, class([error]), [error]] do
          assert Sealed.reported(Run, fn -> {:error, kept} end) == {:error, kept}
        end

        assert {:error, [%Sealed.Error{}, %Sealed.Error{}]} =
                 Sealed.reported(Run, fn ->
                   {:error, [error, RuntimeError.exception("CANARY")]}
                 end)

        both = class([error, RuntimeError.exception("CANARY")])
        assert {:error, %Sealed.Error{}} = Sealed.reported(Run, fn -> {:error, both} end)
        assert ^error = catch_error(Sealed.reported(Run, fn -> raise error end))
      end
    end

    test "names an error that is no exception" do
      for error <- [{:down, "CANARY"}, "CANARY", ["CANARY" | "CANARY"]] do
        assert Sealed.reported(Run, fn -> {:error, error} end) == {:error, :not_an_exception}
      end

      assert Sealed.reported(Run, fn -> {:ok, :completed} end) == {:ok, :completed}
    end

    test "names what is raised, with the arities of its stack" do
      raising = fn -> Base.decode16!(Process.get(:unset, %{"CANARY" => 1})) end

      {error, stack} =
        try do
          Sealed.reported(Run, raising)
        rescue
          error -> {error, __STACKTRACE__}
        end

      assert %Sealed.Error{type: "FunctionClauseError"} = error
      assert stack != []
      refute inspect(stack) =~ "CANARY"

      assert catch_exit(
               Sealed.reported(Run, fn ->
                 exit({:timeout, {GenServer, :call, [self(), "CANARY"]}})
               end)
             ) == :timeout
    end

    test "is no more than the call on a host that encrypts nothing" do
      error = RuntimeError.exception("SYNTHETIC")
      assert Sealed.reported(AshAgent.Test.Run, fn -> {:error, error} end) == {:error, error}
      assert ^error = catch_error(Sealed.reported(AshAgent.Test.Run, fn -> raise error end))
    end
  end

  test "a budget left unsettled is logged by the type of its error", %{nurse: nurse} do
    run = start!(nurse)
    refuse!("sealed_runs", "NEW.budget_lock IS DISTINCT FROM OLD.budget_lock")
    used = %{prompt_tokens: 3, output_tokens: 4}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert %Run{} = Budget.settle(run, used, actor: %{id: "machinery"})
      end)

    assert log =~ "7 tokens of epoch" and log =~ "left unsettled: Ash.Error.Unknown"
    refute log =~ "CANARY"
  end
end

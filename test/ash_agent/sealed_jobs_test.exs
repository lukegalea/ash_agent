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

  defp reload(%resource{id: id}), do: Ash.get!(resource, id)

  # The record as `attrs` leave it, with a job of `trigger` for it and no other.
  defp job!(record, trigger, attrs) do
    Repo.query!("DELETE FROM oban_jobs")
    record = Ash.Seed.update!(record, attrs)
    AshOban.run_trigger(record, trigger)
    record
  end

  # `action` on `record`, as a job has it.
  defp by_job(record, action) do
    record
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_context(AshOban.build_context(nil))
    |> Map.put(:action, Ash.Resource.Info.action(record.__struct__, action))
  end

  defp assert_named({result, log, jobs}) do
    assert %{failure: 1, success: 0} = result
    assert log =~ @named and jobs =~ @named
    refute log =~ "around_transaction"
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

  describe "an action a host puts a trigger on" do
    @triggers [
      apply_decision: :awaiting_approval,
      provide_info: :request_info,
      apply_resolution: :outcome_unknown,
      cancel: :ready
    ]

    for {trigger, status} <- @triggers do
      test "names a refused write of an invocation: #{trigger}", %{nurse: nurse} do
        call = job!(post_notice!(nurse), unquote(trigger), %{status: unquote(status)})
        refuse!("sealed_invocations", "NEW.revision <> OLD.revision")
        assert_named(drain())
        assert reload(call).status == unquote(status)
      end

      test "names what a change of the host says: #{trigger}", %{nurse: nurse} do
        call = job!(post_notice!(nurse), unquote(trigger), %{status: unquote(status)})
        Process.put(:sealed_refusal, "the CANARY is missing")
        assert_named(drain())
        assert reload(call).status == unquote(status)
      end
    end

    test "names a refused write of a run", %{nurse: nurse} do
      job!(start!(nurse), :cancel, %{status: :waiting, blocked_on: :review})
      refuse!("sealed_runs", "NEW.status = 'cancelled'")
      assert_named(drain())
    end

    test "names what the package says", %{nurse: nurse} do
      job!(start!(nurse), :cancel, %{status: :completed})
      assert_named(drain())
    end

    test "names a request that is refused" do
      AshOban.schedule(Invocation, :invoke)
      assert {%{failure: 1, success: 0}, log, jobs} = drain()
      assert log <> jobs =~ @named

      input = %{target: "CANARY.no_such_target", key: "by a person"}

      assert {:error, error} =
               Invocation
               |> Ash.ActionInput.for_action(:invoke, input, actor: %{id: "a"})
               |> Ash.run_action()

      assert Exception.message(error) =~ "CANARY is not an Ash resource"
    end

    test "names what an action of the host raises", %{nurse: nurse} do
      call = job!(post_notice!(nurse), :collect, %{status: :ready})
      assert_named(drain())

      collect = Ash.Changeset.for_update(call, :collect, %{}, actor: nurse)
      assert Exception.message(catch_error(Ash.update!(collect))) =~ "no CANARY to collect"
    end

    test "keeps what the action's own error handler decides", %{nurse: nurse} do
      call = post_notice!(nurse)
      refused = RuntimeError.exception("CANARY")
      kept = Ash.Changeset.new(call)

      for {answer, handled} <- [
            {:ignore, :ignore},
            {kept, kept},
            {{kept, refused}, {kept, %Sealed.Error{type: "RuntimeError"}}},
            {refused, %Sealed.Error{type: "RuntimeError"}}
          ] do
        changeset = Ash.Changeset.handle_errors(by_job(call, :collect), fn _, _ -> answer end)
        changeset = Sealed.NameErrors.change(changeset, [], %{})
        assert changeset.handle_errors.(changeset, refused) == handled
      end
    end

    test "names an error found before the package's change", %{nurse: nurse} do
      refused = Ash.Changeset.add_error(by_job(post_notice!(nurse), :collect), "the CANARY")
      assert %{errors: [%Sealed.Error{}]} = Sealed.NameErrors.change(refused, [], %{})
    end

    test "is left as it is when nobody's trigger runs it", %{nurse: nurse} do
      call = post_notice!(nurse)
      assert Sealed.for_trigger?(by_job(call, :collect))
      refute Sealed.for_trigger?(by_job(call, :claim))
      refute Sealed.for_trigger?(%{by_job(call, :collect) | context: %{}})
      refute Sealed.for_trigger?(%{by_job(call, :collect) | resource: AshAgent.Test.Run})
    end

    test "is left as it is on a host that encrypts nothing" do
      cancel = by_job(struct(AshAgent.Test.Sealed.Plain, status: :ready), :request_cancel)
      refute Sealed.for_trigger?(cancel)
      assert Sealed.NameErrors.change(cancel, [], %{}) == cancel
    end

    test "is atomic where it must be, and for anybody else", %{nurse: nurse} do
      collect = by_job(post_notice!(nurse), :collect)
      assert {:not_atomic, _why} = Sealed.NameErrors.atomic(collect, [], %{})

      for changeset <- [%{collect | context: %{}}, put_in(collect.action.require_atomic?, true)],
          do: assert(Sealed.NameErrors.atomic(changeset, [], %{}) == :ok)
    end

    test "says all of it to a person who calls it", %{nurse: nurse} do
      call = Ash.Seed.update!(post_notice!(nurse), %{status: :request_info})
      Process.put(:sealed_refusal, "the SYNTHETIC answer is missing")

      for action <- [:apply_decision, :provide_info, :apply_resolution, :request_cancel] do
        assert {:error, error} =
                 call |> Ash.Changeset.for_update(action, %{}, actor: nurse) |> Ash.update()

        assert Exception.message(error) =~ "the SYNTHETIC answer is missing"
        assert Enum.any?(error.errors, &(Map.get(&1, :field) == :status))
      end

      run = Ash.Seed.update!(start!(nurse), %{status: :completed})
      cancel = Ash.Changeset.for_update(run, :request_cancel, %{}, actor: nurse)
      assert {:error, error} = Ash.update(cancel)
      refute Exception.message(error) =~ @named
      assert Exception.message(error) =~ "completed"
    end
  end

  describe "the event of a step or a call that raised" do
    @raised [
      {[:ash_agent, :run, :step, :exception], :step},
      {[:ash_agent, :invocation, :execute, :exception], :tool}
    ]

    setup do
      events = for {event, _kind} <- @raised, do: event
      ref = :telemetry_test.attach_event_handlers(self(), events)
      on_exit(fn -> :telemetry.detach(ref) end)
      %{ref: ref}
    end

    for {event, kind} <- @raised do
      test "names it: #{kind}", %{nurse: nurse, ref: ref} do
        Process.put(:actor_for_claimed, fn _row ->
          Base.decode16!(Process.get(:unset, %{"CANARY" => 1}))
        end)

        raised = catch_error(run!(unquote(kind), nurse))
        assert %Sealed.Error{type: "FunctionClauseError"} = raised

        assert_received {unquote(event), ^ref, _measured, %{kind: :error, reason: reason} = meta}
        assert %Sealed.Error{} = reason
        refute inspect(reason) <> inspect(meta.stacktrace) =~ "CANARY"

        assert AshAgent.OpenTelemetry.status(unquote(kind), reason) ==
                 {:error, %{"error.type" => "FunctionClauseError"}}
      end

      test "says why it exited, and not with what: #{kind}", %{nurse: nurse, ref: ref} do
        Process.put(:actor_for_claimed, fn _row ->
          exit({:timeout, {GenServer, :call, [self(), "CANARY"]}})
        end)

        assert catch_exit(run!(unquote(kind), nurse)) == :timeout
        assert_received {unquote(event), ^ref, _measured, %{kind: :exit, reason: :timeout}}
      end
    end

    defp run!(:step, nurse),
      do: AshAgent.Run.Stepper.step(Run, start!(nurse).id, actor: %{id: "machinery"})

    defp run!(:tool, nurse) do
      call = post_notice!(nurse)
      AshAgent.Invocation.Executor.execute(Invocation, call.id, actor: %{id: "machinery"})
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

  describe "a transaction around the call" do
    defp refused(fun) do
      assert {:error, reason} = Repo.transaction(fun)
      assert [%Sealed.Error{}] = List.wrap(reason)
      refute inspect(reason, structs: false) =~ "CANARY"
    end

    defp generic(%resource{id: id}, action) do
      resource
      |> Ash.ActionInput.for_action(action, %{primary_key: %{"id" => id}},
        actor: %{id: "machinery"}
      )
      |> Ash.run_action()
    end

    test "is rolled back by a step", %{nurse: nurse} do
      run = start!(nurse)
      refuse!("sealed_runs", "NEW.status = 'running'")
      refused(fn -> generic(run, :step) end)
    end

    test "is rolled back by a call", %{nurse: nurse} do
      call = post_notice!(nurse)
      refuse!("sealed_invocations", "NEW.status = 'executing'")
      refused(fn -> generic(call, :execute) end)
    end

    test "is rolled back by a reconciliation", %{nurse: nurse} do
      past = DateTime.add(DateTime.utc_now(), -60)
      attrs = %{status: :executing, lease_expires_at: past, execution_epoch: 1}
      call = Ash.Seed.update!(post_notice!(nurse), attrs)
      refuse!("sealed_invocations", "NEW.revision <> OLD.revision")
      refused(fn -> generic(call, :reconcile) end)
    end

    # Ash warns of any hook outside the transaction, which this one may run in.
    @tag :capture_log
    test "is rolled back by an update", %{nurse: nurse} do
      call = post_notice!(nurse)
      refuse!("sealed_invocations", "NEW.revision <> OLD.revision")

      refused(fn ->
        call
        |> Ash.Changeset.new()
        |> Ash.Changeset.set_context(AshOban.build_context(nil))
        |> Ash.Changeset.for_update(:request_cancel, %{}, actor: %{id: "machinery"})
        |> Ash.update()
      end)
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

      for {given, named} <- [
            {:left, :left},
            {{:left, "CANARY"}, :not_an_exception},
            {RuntimeError.exception("CANARY"), %Sealed.Error{type: "RuntimeError"}}
          ] do
        rolled_back = fn -> Sealed.reported(Run, fn -> Repo.rollback(given) end) end
        assert Repo.transaction(rolled_back) == {:error, named}
      end

      assert catch_throw(Sealed.reported(Run, fn -> throw({:halt, "CANARY"}) end)) == :halt
      assert catch_throw(Sealed.reported(Run, fn -> throw("CANARY") end)) == :not_an_exception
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

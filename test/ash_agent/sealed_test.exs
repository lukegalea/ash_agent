# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.SealedTest do
  @moduledoc """
  The whole life of a run on a host that encrypts content at rest (`AshAgent.Test.Sealed.Run`),
  in both ways a host may seal (`AshAgent.Test.Sealed.Vault`).

  Every text that is content holds the word `CANARY`. After each test no column of the three
  tables holds it in the clear, and no telemetry event and no log line of the test did.
  """

  # Serial: the scripted model is one named process, and the vault, the done-condition and the
  # runtime's prepare_messages are set in the application environment.
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Mission.Approval
  alias AshAgent.Mission.DoneCondition.Evidence
  alias AshAgent.Run.{Journal, Park, Stepper}
  alias AshAgent.Sealed
  alias AshAgent.Test.{Board, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Sealed.{Agents, Invocation, Run, Step, Unsealed, Vault}
  alias Spark.Dsl.Transformer

  @agent "clinic.sealed_reader"
  @input "SYNTHETIC CANARY: what is missing for RN-1?"
  @variables %{"ward" => "ward CANARY"}
  @reason "SYNTHETIC CANARY: the register needs a login."
  @evidence ["call-CANARY-1"]
  @note "SYNTHETIC CANARY: check the expired ones too."

  @judged %{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC: the answer is courteous."}

  @observed %{
    "id" => "AC-2",
    "version" => 1,
    "wording" => "SYNTHETIC: nothing is missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => "nothing"}}]
  }

  @events [
    [:ash_agent, :run, :step, :start],
    [:ash_agent, :run, :step, :stop],
    [:ash_agent, :run, :step, :exception],
    [:ash_agent, :run, :park],
    [:ash_agent, :run, :fail_fast],
    [:ash_agent, :mission, :verdict],
    [:ash_agent, :invocation, :execute, :start],
    [:ash_agent, :invocation, :execute, :stop],
    [:ash_agent, :invocation, :execute, :exception]
  ]

  setup context do
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      Vault.restore()
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_done_condition)
      Application.delete_env(:ash_agent, :test_prepare)
    end)

    Vault.style(context[:style] || :vault)
    ScriptedModel.script!([])
    Board.start!()

    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}

    versions =
      for agent <- [Agents.Reader, Agents.Lead], into: %{} do
        version = agent |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
        ExecutionIdentity.grant_start(nurse.id, version.key)
        {version.key, version}
      end

    handler = {__MODULE__, self()}
    :telemetry.attach_many(handler, @events, &__MODULE__.heard/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    %{nurse: nurse, version: versions[@agent]}
  end

  def heard(event, _measurements, metadata, pid), do: send(pid, {:heard, event, metadata})

  # --- driving a run ---------------------------------------------------------

  defp machinery, do: [actor: %{id: "machinery"}]
  defp reload(%resource{id: id}), do: Ash.get!(resource, id)
  defp value(record, field), do: record |> reload() |> Journal.value(field, [])
  defp step(run), do: Stepper.step(Run, run.id, machinery())

  defp sealed_column(value),
    do: value |> :erlang.term_to_binary() |> Vault.seal() |> Base.encode64()

  defp act(run, action, input, actor),
    do: run |> reload() |> Ash.Changeset.for_update(action, input, actor: actor) |> Ash.update()

  defp act!(run, action, input, actor) do
    assert {:ok, run} = act(run, action, input, actor)
    run
  end

  defp start!(nurse, attrs \\ %{}) do
    attrs = Map.merge(%{variables: @variables}, attrs)
    Domain.start_sealed_run!(@agent, @input, attrs, actor: nurse)
  end

  defp mission!(%{nurse: nurse, version: version}, criteria) do
    mission =
      Domain.define_mission!(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: criteria,
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id,
          max_tool_calls: 8,
          write_scope: %{"actions" => ["AshAgent.Test.CredentialCheck.record"]}
        },
        actor: %{id: "author"}
      )

    Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
  end

  defp under_mission!(context, criteria \\ [@judged]),
    do: start!(context.nurse, %{mission_id: mission!(context, criteria).id})

  defp park do
    Application.put_env(:ash_agent, :test_prepare, fn _run, _messages ->
      {:park, :needs_person, %Park{kind: hd(Park.kinds()), detail: @reason, evidence: @evidence}}
    end)
  end

  defp go_on, do: Application.delete_env(:ash_agent, :test_prepare)

  defp parked!(run) do
    park()
    assert {:ok, :waiting} = step(run)
    go_on()
    assert %{status: :waiting, blocked_on: :needs_person} = reload(run)
    assert value(run, :blocked_reason) == @reason
    assert value(run, :park_evidence) == @evidence
    run
  end

  defp assert_unparked(run) do
    assert value(run, :blocked_reason) == nil
    assert value(run, :park_evidence) == nil
    assert %{encrypted_blocked_reason: nil, encrypted_park_evidence: nil} = reload(run)
  end

  defp answer(text), do: {:text, Jason.encode!(%{"missing" => text})}

  defp steps(run) do
    {:ok, steps} = Journal.steps(run, [])
    steps
  end

  defp text(run), do: Enum.map_join(steps(run), "\n", &inspect(&1.parts))

  defp calls(run), do: Invocation |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!()

  # The step in a process of its own, as a worker takes it: what kills it does not kill the test.
  defp step_apart(run) do
    test = self()
    callers = [test | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        send(test, {:stepped, self(), step(run)})
      end)

    receive do
      {:stepped, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:died, reason}
    after
      5_000 -> flunk("the step neither answered nor died")
    end
  end

  # --- nothing in the clear --------------------------------------------------

  # Runs `fun`, then looks for the canary where the host would not expect it.
  defp sealed(fun) do
    log = ExUnit.CaptureLog.capture_log([level: :info], fun)
    assert_sealed()
    refute log =~ "CANARY"
    log
  end

  defp assert_sealed do
    for table <- ~w(sealed_runs sealed_steps sealed_invocations) do
      %{rows: rows} = Repo.query!("SELECT to_jsonb(t)::text FROM #{table} t")
      for [row] <- rows, do: refute(row =~ "CANARY", "#{table} holds content: #{row}")
    end

    for {event, metadata} <- heard() do
      shown = inspect(metadata, structs: false, limit: :infinity, printable_limit: :infinity)
      refute shown =~ "CANARY", "#{inspect(event)} carries content"
    end
  end

  defp heard(acc \\ []) do
    receive do
      {:heard, event, metadata} -> heard([{event, metadata} | acc])
    after
      0 -> acc
    end
  end

  # --- the life of a run -----------------------------------------------------

  for style <- [:vault, :change] do
    describe "a host that seals by its #{style}" do
      @describetag style: style

      test "parks, resumes, calls a tool, is repaired, accepted and continued, and rejected",
           %{nurse: nurse} = context do
        sealed(fn ->
          ScriptedModel.script!([
            {:tools,
             [
               {"c1", "credential_check_record",
                %{
                  "input" => %{"licence_number" => "RN-1", "clinician_name" => "Dana CANARY"}
                }}
             ]},
            answer("the CANARY form"),
            answer("two CANARY forms"),
            answer("three CANARY forms")
          ])

          # Not `insufficient`, which a verdict that could not be read counts as.
          Application.put_env(:ash_agent, :test_done_condition,
            judge: fn _criterion, _run, _mission, _opts ->
              {:ok, %{"verdict" => "review", "reasons" => ["it says CANARY"]}}
            end
          )

          run = under_mission!(context)
          assert value(run, :input) == @input
          assert value(run, :variables) == @variables

          run |> parked!() |> act!(:resume, %{note: @note}, nurse)
          assert_unparked(run)
          assert %{status: :queued} = reload(run)

          # A tool call, its arguments and its result.
          assert {:ok, :waiting} = step(run)
          assert [call] = calls(run)
          assert value(call, :args)["clinician_name"] == "Dana CANARY"
          assert {:ok, :succeeded} = Executor.execute(Invocation, call.id, machinery())

          assert {:ok, :waiting} = step(run)
          assert %{blocked_on: :review} = reload(run)
          assert value(run, :output) == %{"value" => %{"missing" => "the CANARY form"}}

          # Sent back: the answer it held is gone, the verdict has the decision.
          act!(run, :decide, %{decision: :repair, note: @note}, nurse)
          assert %{status: :queued, repair_count: 1, encrypted_output: nil} = reload(run)
          assert value(run, :output) == nil

          assert %{
                   "verdict" => "review",
                   "decision" => %{"decision" => "repair", "note" => @note}
                 } =
                   value(run, :verdict)

          assert {:ok, :waiting} = step(run)

          refute Map.has_key?(value(run, :verdict), "decision")
          act!(run, :decide, %{decision: :accept, note: @note}, nurse)
          assert %{status: :completed, blocked_on: nil} = reload(run)
          assert value(run, :output) == %{"value" => %{"missing" => "two CANARY forms"}}

          nurse_id = nurse.id

          assert %{
                   "verdict" => "review",
                   "criteria" => [%{"id" => "AC-1"}],
                   "decision" => %{"decision" => "accept", "by" => %{"id" => ^nurse_id}}
                 } = value(run, :verdict)

          act!(run, :accept, %{digest: "sha256:1"}, nurse)
          assert value(run, :output) == %{"value" => %{"missing" => "two CANARY forms"}}

          again =
            Run
            |> Ash.Changeset.for_create(:continue, %{run_id: run.id, note: @note}, actor: nurse)
            |> Ash.create!()

          assert value(again, :variables) == @variables
          assert text(again) =~ "two CANARY forms"
          assert text(again) =~ @input

          assert {:ok, :waiting} = step(again)
          act!(again, :decide, %{decision: :reject, note: @note}, nurse)
          assert %{status: :failed, error_code: "verdict_rejected"} = reload(again)
          assert %{"decision" => %{"decision" => "reject"}} = value(again, :verdict)

          # Every model call read the variable, and every verdict event the verdict.
          outcomes =
            for {[:ash_agent, :mission, :verdict], meta} <- heard_kept(),
                do: {meta.source, meta.verdict, meta.outcome}

          assert outcomes == [
                   {:done_condition, "review", :waiting},
                   {:decision, "review", :queued},
                   {:done_condition, "review", :waiting},
                   {:decision, "review", :completed},
                   {:done_condition, "review", :waiting},
                   {:decision, "review", :failed}
                 ]
        end)

        # The instructions of every model call held the variable's value.
        for request <- ScriptedModel.requests(),
            do:
              assert(inspect(request.messages, structs: false, limit: :infinity) =~ "ward CANARY")
      end

      test "a decision no person made writes nothing", %{nurse: nurse} = context do
        sealed(fn ->
          ScriptedModel.script!([answer("the CANARY form")])
          run = under_mission!(context)
          assert {:ok, :waiting} = step(run)
          before = reload(run)

          bot = %{automation: "bot", for: nurse, agent: @agent}
          assert {:error, error} = act(run, :decide, %{decision: :repair, note: @note}, bot)
          refute inspect(error, structs: true) =~ "CANARY"
          assert reload(run).encrypted_verdict == before.encrypted_verdict
          assert value(run, :output) == %{"value" => %{"missing" => "the CANARY form"}}
        end)
      end

      test "fails on its checks with the answer kept, after its repair turn", context do
        sealed(fn ->
          ScriptedModel.script!([answer("one CANARY"), answer("two CANARY")])
          run = under_mission!(context, [@observed])

          assert {:ok, :queued} = step(run)
          assert value(run, :output) == nil
          assert {:ok, :failed} = step(run)
          assert %{error_code: "criteria_not_met"} = reload(run)
          assert value(run, :output) == %{"value" => %{"missing" => "two CANARY"}}
          assert %{"verdict" => "not_met"} = value(run, :verdict)
        end)
      end

      test "fails at the limit of its parks with the last reason kept", %{nurse: nurse} do
        sealed(fn ->
          run = start!(nurse)

          for _ <- 1..3 do
            run |> parked!() |> act!(:resume, %{}, nurse)
            assert_unparked(run)
          end

          park()
          assert {:ok, :failed} = step(run)
          assert %{error_code: "park_limit", park_count: 3} = reload(run)
          assert value(run, :blocked_reason) == @reason
        end)
      end

      test "is cancelled while parked, its key destroyed or not", %{nurse: nurse} do
        sealed(fn ->
          for destroyed? <- [false, true] do
            run = nurse |> start!() |> parked!()
            if destroyed?, do: Vault.destroy_key()
            act!(run, :request_cancel, %{}, nurse)
            assert %{status: :cancelled} = reload(run)
            assert_unparked(run)
          end
        end)
      end

      test "is left to a person after three checks that never finished, and repaired",
           %{nurse: nurse} = context do
        sealed(fn ->
          Application.put_env(:ash_agent, :test_done_condition,
            lease_for: 0,
            judge: fn _criterion, _run, _mission, _opts -> exit_linked() end
          )

          ScriptedModel.script!(for n <- 1..4, do: answer("#{n} CANARY"))
          run = under_mission!(context)

          for _ <- 1..3 do
            assert {:died, :stopped} = step_apart(run)
            assert %{status: :running} = reload(run)
            assert value(run, :verdict) == nil
            assert %{status: :queued} = act!(run, :recover, %{}, %{id: "machinery"})
          end

          assert {:ok, :waiting} = step_apart(run)
          assert length(ScriptedModel.requests()) == 3
          assert value(run, :output) == %{"value" => %{"missing" => "3 CANARY"}}
          assert %{"verdict" => "insufficient"} = value(run, :verdict)

          Application.delete_env(:ash_agent, :test_done_condition)
          act!(run, :decide, %{decision: :repair, note: @note}, nurse)
          assert value(run, :output) == nil
          assert {:ok, :waiting} = step(run)
          assert value(run, :output) == %{"value" => %{"missing" => "4 CANARY"}}
        end)
      end

      test "delegates: the child gets its variables and its report is read", %{nurse: nurse} do
        sealed(fn ->
          ScriptedModel.script!([
            {:tools,
             [
               {"d1", "delegate_sealed",
                %{
                  "input" => %{
                    "agent" => @agent,
                    "task" => "SYNTHETIC CANARY: read the checks",
                    "tools" => ["checks_in_run"],
                    "variables" => @variables
                  }
                }}
             ]}
          ])

          run =
            Domain.start_sealed_run!("clinic.sealed_lead", @input, %{variables: @variables},
              actor: nurse
            )

          assert {:ok, :waiting} = step(run)
          assert [call] = calls(run)
          assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, machinery())
          assert [child] = Run |> Ash.Query.filter(parent_run_id == ^run.id) |> Ash.read!()
          assert value(child, :variables) == @variables

          ScriptedModel.script!([
            {:text, "SYNTHETIC CANARY: none lapsed"},
            {:text, ~s({"summary": "SYNTHETIC CANARY: all read"})},
            {:text, "SYNTHETIC CANARY: done"}
          ])

          assert finish(child) == :completed
          assert %{status: :succeeded} = reload(call)
          assert {:ok, :completed} = step(run)
          assert text(run) =~ "CANARY: all read"
        end)
      end

      test "a variable the child does not declare is refused", %{nurse: nurse} do
        ScriptedModel.script!([
          {:tools,
           [
             {"d1", "delegate_sealed",
              %{
                "input" => %{
                  "agent" => @agent,
                  "task" => "SYNTHETIC: read the checks",
                  "tools" => ["checks_in_run"],
                  "variables" => Map.put(@variables, "bed", "4")
                }
              }}
           ]}
        ])

        run =
          Domain.start_sealed_run!("clinic.sealed_lead", @input, %{variables: @variables},
            actor: nurse
          )

        assert {:ok, :waiting} = step(run)
        assert [call] = calls(run)
        Executor.execute(Invocation, call.id, machinery())
        assert inspect(value(call, :rejection_details)) =~ "declares no variable"
      end
    end
  end

  defp exit_linked, do: fn -> exit(:stopped) end |> Task.async() |> Task.await()

  defp finish(run) do
    case step(run) do
      {:ok, :queued} -> finish(run)
      {:ok, outcome} -> outcome
    end
  end

  # What was heard so far, oldest first, left in place for `assert_sealed/0`.
  defp heard_kept do
    events = Enum.reverse(heard())
    for {event, metadata} <- events, do: send(self(), {:heard, event, metadata})
    events
  end

  describe "a key that is gone" do
    test "fails the run before the model is asked", %{nurse: nurse} do
      run = start!(nurse, %{})
      Repo.query!("UPDATE sealed_runs SET encrypted_input = NULL")
      Vault.destroy_key()
      assert {:ok, :failed} = step(run)
      assert %{error_code: "journal_unreadable"} = reload(run)
      assert ScriptedModel.requests() == []
    end
  end

  describe "a completed run whose key is gone" do
    test "is not accepted, nor continued", %{nurse: nurse} do
      ScriptedModel.script!([answer("one CANARY form")])
      run = start!(nurse)
      assert {:ok, :completed} = step(run)
      Vault.destroy_key()

      assert {:error, error} = act(run, :accept, %{digest: "sha256:1"}, nurse)
      assert Exception.message(error) =~ "can no longer be read"
      assert %{status: :completed, accepted_at: nil, accepted_digest: nil} = reload(run)

      assert {:error, _unreadable} =
               Run
               |> Ash.Changeset.for_create(:continue, %{run_id: run.id, note: @note},
                 actor: nurse
               )
               |> Ash.create()

      assert [_only_this] = Ash.read!(Run)
    end

    test "is not accepted when only its answer is left to read", %{nurse: nurse} do
      run =
        Ash.Seed.seed!(Run, %{
          run_key: "only-an-answer",
          agent_key: @agent,
          agent_version_id: Ash.UUID.generate(),
          status: :completed,
          encrypted_variables: sealed_column(%{}),
          encrypted_output: sealed_column(%{"value" => "CANARY"})
        })

      assert value(run, :output) == %{"value" => "CANARY"}
      Vault.destroy_key()
      assert {:error, error} = act(run, :accept, %{digest: "sha256:1"}, nurse)
      assert Exception.message(error) =~ "can no longer be read"
    end
  end

  describe "a variable with no value" do
    test "is refused", %{nurse: nurse} do
      assert {:error, error} =
               Domain.start_sealed_run(@agent, @input, %{variables: %{}}, actor: nurse)

      assert Exception.message(error) =~ "gives no value for ward"
    end
  end

  describe "a host that encrypts one field of content" do
    test "is one whose errors are named by their type" do
      plain = {AshAgent.Test.Run, AshAgent.Test.Step, AshAgent.Test.Invocation}
      {run, step, invocation} = plain
      refute Sealed.encrypts?(run)
      refute Sealed.encrypts?(invocation)
      assert Sealed.encrypts?(Run)
      assert Sealed.encrypts?(Invocation)

      without = fn resource, field ->
        Transformer.remove_entity(
          resource.spark_dsl_config(),
          [:attributes],
          &(&1.name == field)
        )
      end

      for field <- [:input, :output, :variables, :verdict, :blocked_reason, :park_evidence],
          do: assert(Sealed.encrypts?(without.(run, field), step, invocation), "#{field}")

      assert Sealed.encrypts?(run, without.(step, :parts), invocation)

      for field <- [:args, :result, :rejection_details] do
        assert Sealed.encrypts?(run, step, without.(invocation, field)), "#{field}"
        assert Sealed.encrypts?(nil, nil, without.(invocation, field)), "#{field}"
      end
    end

    test "is no other resource: nothing leads from one to a run" do
      for resource <- [AshAgent.Test.Clinician, AshAgent.Test.Sealed.Step, AshAgent.Test.Referral] do
        refute Sealed.encrypts?(resource)
        assert Sealed.reported(resource, fn -> {:error, :"in full"} end) == {:error, :"in full"}
        raised = fn -> Sealed.reported(resource, fn -> raise "in full" end) end
        assert_raise RuntimeError, "in full", raised
      end
    end

    test "names them so in a log line and in the event of a step" do
      error = ArgumentError.exception("CANARY")
      assert Sealed.error(error, Run) == "ArgumentError"
      assert Sealed.error({:down, "CANARY"}, Invocation) == "(not an exception)"
      assert Sealed.error(error, AshAgent.Test.Run) == "CANARY"
      assert Sealed.error(error, AshAgent.Test.Run, []) =~ "** (ArgumentError) CANARY"

      assert Sealed.result({:error, {:down, "CANARY"}}, Run) == {:error, :not_an_exception}
      assert Sealed.result({:error, error}, AshAgent.Test.Run) == {:error, error}
      assert Sealed.result({:ok, :completed}, Run) == {:ok, :completed}
    end

    test "an event names any exception by its type, in one that can always be shown" do
      errors = [
        ArgumentError.exception("CANARY"),
        KeyError.exception(key: "CANARY", term: %{"CANARY" => 1}),
        %FunctionClauseError{module: __MODULE__, function: :CANARY, arity: 1},
        Ash.Error.to_error_class([RuntimeError.exception("CANARY")]),
        Ash.Error.Changes.InvalidArgument.exception(field: :a, message: "CANARY"),
        %Postgrex.Error{postgres: %{code: :x, message: "CANARY"}},
        DBConnection.ConnectionError.exception("CANARY"),
        %Ecto.ConstraintError{type: :unique, constraint: "CANARY", message: "CANARY"},
        %Ecto.StaleEntryError{message: "CANARY"}
      ]

      for error <- errors do
        type = inspect(error.__struct__)
        assert {:error, %Sealed.Error{type: ^type} = kept} = Sealed.result({:error, error}, Run)
        assert Exception.message(kept) =~ type
        refute Exception.format(:error, kept) <> inspect(kept) =~ "CANARY"

        for kind <- [:step, :tool], result <- [error, kept] do
          assert AshAgent.OpenTelemetry.status(kind, {:error, result}) ==
                   {:error, %{"error.type" => type}}
        end
      end
    end
  end

  # The database refuses to end a row of `table`, and quotes content when it does.
  defp refuse_ending(table) do
    Repo.query!("""
    CREATE FUNCTION refuse_ending() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'refused: CANARY' USING ERRCODE = '22P05';
    END $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_ending BEFORE UPDATE ON #{table}
    FOR EACH ROW WHEN (NEW.status IN ('failed', 'succeeded')) EXECUTE FUNCTION refuse_ending()
    """)
  end

  defp post_notice!(nurse) do
    Invocation
    |> Ash.ActionInput.for_action(
      :invoke,
      %{
        target: "AshAgent.Test.CredentialCheck.post_notice",
        args: %{licence_number: "RN-CANARY"},
        key: "sealed-post"
      },
      actor: nurse
    )
    |> Ash.run_action!()
  end

  describe "the log" do
    test "names the kind of what a model call raised", %{nurse: nurse} do
      ScriptedModel.script!([{:during, fn -> raise ArgumentError, @reason end, answer("x")}])
      run = start!(nurse)
      assert sealed(fn -> assert {:ok, :interrupted} = step(run) end) =~ "ArgumentError"
    end

    test "names the kind of a refused write", %{nurse: nurse} do
      Repo.query!("""
      CREATE FUNCTION refuse_sealed_step() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'refused: CANARY' USING ERRCODE = '22P05';
      END $$ LANGUAGE plpgsql
      """)

      run = start!(nurse)

      Repo.query!("""
      CREATE TRIGGER refuse_sealed_step BEFORE INSERT ON sealed_steps
      FOR EACH ROW EXECUTE FUNCTION refuse_sealed_step()
      """)

      ScriptedModel.script!([answer("x")])
      log = sealed(fn -> assert {:ok, :failed} = step(run) end)
      assert log =~ "step write refused: permanent error: Postgrex.Error"
    end

    test "and the event of a step that could not be written name its kind", %{nurse: nurse} do
      Application.put_env(:ash_agent, :test_prepare, fn _run, _messages ->
        {:fail, :permanent, "no_login", "no login"}
      end)

      run = start!(nurse)
      refuse_ending("sealed_runs")
      sealed(fn -> assert {:error, _refused} = step(run) end)
    end

    test "and the event of a call that could not be written name its kind", %{nurse: nurse} do
      call = post_notice!(nurse)
      refuse_ending("sealed_invocations")

      sealed(fn ->
        assert {:error, _refused} = Executor.execute(Invocation, call.id, machinery())
      end)
    end

    test "names the kind of what a tool call raised", %{nurse: nurse} do
      Board.mode({:raise, @reason})

      call = post_notice!(nurse)
      log = sealed(fn -> Executor.execute(Invocation, call.id, machinery()) end)
      assert log =~ "post_notice raised: Ash.Error.Unknown"
    end

    test "names a run's refusal by its code, without the host's reason", %{nurse: nurse} do
      Application.put_env(:ash_agent, :test_prepare, fn _run, _messages ->
        {:fail, :permanent, "no_login", @reason}
      end)

      run = start!(nurse)
      assert sealed(fn -> assert {:ok, :failed} = step(run) end) =~ "no_login"
    end

    test "shows arities, not the arguments of a call that matched no clause" do
      stack = [{String, :upcase, ["CANARY"], []}, {fn _ -> 1 end, ["CANARY"], []}]
      assert Sealed.stack(stack) =~ "String.upcase/1"
      refute Sealed.stack(stack) =~ "CANARY"
    end
  end

  describe "the default evidence of a done-condition" do
    test "is of opened rows", %{nurse: nurse} do
      records = AshAcceptance.AgentRun.Records

      # The package reaches it by name; it is no dependency.
      Code.compile_string("""
      defmodule #{inspect(records)} do
        def from_records(run, steps, invocations, opts), do: {:ok, {run, steps, invocations, opts}}
      end
      """)

      on_exit(fn ->
        :code.purge(records)
        :code.delete(records)
      end)

      ScriptedModel.script!([
        {:tools,
         [
           {"c1", "credential_check_record",
            %{"input" => %{"licence_number" => "RN-1", "clinician_name" => "Dana CANARY"}}}
         ]}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      output = %{"value" => %{"missing" => "x"}}

      assert {:ok, {evidence, [%{parts: [_ | _]}], [call], answer: %{"missing" => "x"}}} =
               Evidence.default(AshAgent.Test.DoneCondition, reload(run), nil, output, [])

      assert %{status: :completed, input: @input, variables: @variables, output: ^output} =
               evidence

      assert %{args: %{"clinician_name" => "Dana CANARY"}, rejection_details: nil} = call
    end
  end

  describe "a field nothing seals" do
    test "is refused, and not dropped" do
      changeset = %Unsealed{id: Ash.UUID.generate()} |> Ash.Changeset.for_update(:write, %{})

      assert %{valid?: false} = Sealed.put(changeset, :lost, nil, %{})

      put = Sealed.put(changeset, :lost, "CANARY", %{})
      refute inspect(put) =~ "CANARY"
      assert {:error, error} = Ash.update(put)
      assert Exception.message(error) =~ "nothing seals it"
      refute Exception.message(error) =~ "CANARY"

      invalid = Sealed.put(changeset, :lost, %{"CANARY" => 1}, %{})
      assert %{valid?: false} = invalid
      refute inspect(invalid) =~ "CANARY"
    end
  end

  describe "what the host does not expect" do
    @tag style: :change
    test "a reason given for a step that does not park is not stored", %{nurse: nurse} do
      run = start!(nurse)
      assert {:ok, run} = act(run, :claim_step, %{}, %{id: "machinery"})

      input = %{epoch: run.lease_epoch, outcome: :running, blocked_reason: @reason}
      act!(run, :record_step, input, %{id: "machinery"})
      assert value(run, :blocked_reason) == nil
    end

    test "the changeset of a continuation does not show the conversation", %{nurse: nurse} do
      ScriptedModel.script!([answer("the CANARY form")])
      run = start!(nurse)
      assert {:ok, :completed} = step(run)

      changeset =
        Ash.Changeset.for_create(Run, :continue, %{run_id: run.id, note: @note}, actor: nurse)

      changeset = Enum.reduce(changeset.before_transaction, changeset, & &1.(&2))
      assert [_, _, _] = changeset.context.ash_agent_continue_steps.()
      refute inspect(changeset, limit: :infinity, printable_limit: :infinity) =~ "CANARY"
    end
  end

  describe "what a host may not seal" do
    for {resource, verifier, field} <- [
          {Run, AshAgent.Run.Verifiers.VerifyHost, :fixtures},
          {Invocation, AshAgent.Invocation.Verifiers.VerifyHost, :error_code},
          {AshAgent.Test.Mission, AshAgent.Mission.Verifiers.VerifyHost, :criteria}
        ] do
      test "#{inspect(field)} of #{inspect(resource)} is refused by its verifier" do
        dsl = unquote(resource).spark_dsl_config()
        assert unquote(verifier).verify(dsl) == :ok

        # What an extension that seals an attribute does to it.
        sealed = Transformer.remove_entity(dsl, [:attributes], &(&1.name == unquote(field)))
        assert {:error, [error]} = unquote(verifier).verify(sealed)
        assert Exception.message(error) =~ "must keep #{inspect(unquote(field))} as an attribute"
      end
    end

    test "is named when its resource is compiled" do
      sealable = [:input, :output, :variables, :blocked_reason, :park_evidence, :verdict]
      dsl = Run.spark_dsl_config()
      assert Sealed.unsealable(dsl, AshAgent.Run, sealable) == []
      assert Sealed.unsealable(dsl, AshAgent.Run, sealable -- [:output]) == [:output]
      assert Sealed.unsealable(Invocation.spark_dsl_config(), AshAgent.Invocation, []) != []
      assert Sealed.unsealable(Step.spark_dsl_config(), AshAgent.Step, [:parts]) == []
    end
  end
end

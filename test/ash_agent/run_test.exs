# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.RunTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  import AshAgent.Test.Refusal

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{CredentialCheck, Invocation, Run}

  @agent "clinic.check_reader"
  @record "credential_check_record"
  @read "credential_check_read"
  @in_run "checks_in_run"

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :check_reader_output)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp published!(extra \\ %{}) do
    CheckReader
    |> Domain.register_agent!()
    |> Domain.publish_agent_version!(extra)
  end

  defp start!(nurse, input \\ "SYNTHETIC: what is missing for clinician RN-1?") do
    published!()
    Domain.start_run!(@agent, input, actor: nurse)
  end

  defp about(record),
    do: %{subject_type: inspect(record.__struct__), subject_id: record.id}

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  defp steps(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp invocations(run),
    do:
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(invocation_key: :asc)
      |> Ash.read!()

  defp execute!(row), do: {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())

  defp needs_step?(run), do: Ash.load!(reload(run), :needs_step).needs_step

  defp record_call(id, licence),
    do:
      {id, @record,
       %{"input" => %{"licence_number" => licence, "clinician_name" => "SYNTHETIC Dana Reyes"}}}

  defp expire_lease!(run) do
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Repo.update_all(
        from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: [lease_expires_at: past]
      )

    :ok
  end

  defp text(message), do: Enum.map_join(message.content, & &1.text)

  defp tool_results(request),
    do: for(%{role: :tool} = message <- request.messages, do: message.tool_call_id)

  describe "start" do
    test "pins the agent's latest published version and queues the first step", %{nurse: nurse} do
      version = published!()
      run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)

      assert %{status: :queued, agent_key: @agent, step_seq: 0} = run
      assert run.agent_version_id == version.id
      assert run.executing_principal == %{type: :person, id: nurse.id}
      assert run.budget_limit == 10_000
      assert DateTime.diff(run.deadline_at, DateTime.utc_now()) in 3_590..3_600
      assert run.run_key =~ ~r/^run:/
      assert needs_step?(run)
    end

    test "an active release that pins the agent's version decides which version a live run starts on",
         %{nurse: nurse} do
      on_exit(&AshAgent.Test.ReleaseManifest.clear/0)
      released = published!()

      # A candidate is published after the release: it is not what live runs start on.
      candidate =
        AshAgent.Test.Agents.CheckReaderCandidate
        |> Domain.register_agent!()
        |> Domain.publish_agent_version!()

      assert candidate.id != released.id and candidate.version > released.version

      assert Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse).agent_version_id ==
               candidate.id

      AshAgent.Test.ReleaseManifest.pin_agent(@agent, released.id)

      assert Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse).agent_version_id ==
               released.id

      # A run that is not live names its own version, as before.
      assert Domain.start_run!(
               @agent,
               "SYNTHETIC: check RN-1",
               %{mode: :eval, agent_version_id: candidate.id},
               actor: nurse
             ).agent_version_id == candidate.id
    end

    test "a requester without the agent's start grant is refused, and no run is written" do
      published!()
      stranger = %{id: "stranger-#{System.unique_integer([:positive])}"}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Invocation.NoPrincipal{} = error]}} =
               Domain.start_run(@agent, "SYNTHETIC: check RN-1", actor: stranger)

      assert error.reason == :no_start_grant
      assert Ash.read!(Run) == []
    end

    test "an agent with no published version cannot be started", %{nurse: nurse} do
      Domain.register_agent!(CheckReader)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.start_run(@agent, "SYNTHETIC: check RN-1", actor: nurse)

      assert Exception.message(error) =~ "no published version of #{@agent}"
    end

    test "an automation authority runs the run as that principal, acting for the requester",
         %{nurse: nurse} do
      published!(%{authority: %{"type" => "automation", "name" => "intake"}})
      run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)

      assert run.executing_principal ==
               %{type: :automation, id: "intake", on_behalf_of: nurse.id, agent: @agent}
    end
  end

  describe "a run about a record" do
    setup do
      published!()

      clinician =
        Domain.register_clinician!(%{
          name: "SYNTHETIC Dana Reyes",
          license_number: "RN-#{System.unique_integer([:positive])}"
        })

      %{clinician: clinician}
    end

    test "names the record, and leaves it for the host's changes on start",
         %{nurse: nurse, clinician: clinician} do
      run =
        Domain.start_run!(@agent, "SYNTHETIC: check RN-1", about(clinician), actor: nurse)

      assert {run.subject_type, run.subject_id} == {"AshAgent.Test.Clinician", clinician.id}
      assert_received {:start_subject, %AshAgent.Test.Clinician{id: id}}
      assert id == clinician.id
    end

    test "is refused when the record is not one the actor can read", %{nurse: nurse} do
      missing = %{subject_type: "AshAgent.Test.Clinician", subject_id: Ash.UUID.generate()}

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.start_run(@agent, "SYNTHETIC: check RN-1", missing, actor: nurse)

      assert Exception.message(error) =~ "is not a record the actor can read"
      assert Ash.read!(Run) == []
    end

    test "is refused when it names half a record, or no resource", %{
      nurse: nurse,
      clinician: clinician
    } do
      for {input, message} <- [
            {%{subject_id: clinician.id}, "is required with subject_id"},
            {%{subject_type: "AshAgent.Test.Clinician"}, "is required with subject_type"},
            {%{subject_type: "AshAgent.Test.NoSuchThing", subject_id: clinician.id},
             "is not an Ash resource with a single primary key"}
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Domain.start_run(@agent, "SYNTHETIC: check RN-1", input, actor: nurse)

        assert Exception.message(error) =~ message
      end

      assert Ash.read!(Run) == []
    end
  end

  describe "trying a draft" do
    defp draft!(instructions, limits \\ %{}) do
      Domain.create_agent_draft!(%{
        key: @agent,
        instructions: instructions,
        model_profile: "in_zone",
        toolset: [],
        limits:
          Map.merge(
            %{
              max_steps: 3,
              max_tool_calls: 3,
              deadline: 600,
              token_budget: 10_000,
              max_repairs: 1
            },
            limits
          )
      })
    end

    defp try!(nurse, draft, attrs \\ %{}) do
      Domain.start_run!(
        @agent,
        "SYNTHETIC: what is missing for clinician RN-1?",
        Map.merge(%{mode: :eval, agent_version_id: draft.id}, attrs),
        actor: nurse
      )
    end

    test "a run that is not live may pin a draft, and its steps carry on", %{nurse: nurse} do
      published!()
      draft = draft!("Answer in one line.")

      run = try!(nurse, draft)
      assert run.agent_version_id == draft.id

      assert {:ok, :completed} = step(run)
      assert [_one] = ScriptedModel.requests()
    end

    test "a live run cannot name its version", %{nurse: nurse} do
      published!()
      draft = draft!("Answer in one line.")

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.start_run(@agent, "x", %{agent_version_id: draft.id}, actor: nurse)

      assert Exception.message(error) =~ "only a run that is not live may name its version"
    end

    test "a version of another agent is refused", %{nurse: nurse} do
      published!()

      other =
        Domain.create_agent_draft!(%{
          key: "clinic.other",
          instructions: "x",
          model_profile: "in_zone",
          toolset: [],
          limits: %{}
        })

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.start_run(@agent, "x", %{mode: :eval, agent_version_id: other.id},
                 actor: nurse
               )

      assert Exception.message(error) =~ "is not a version of #{@agent}"
    end

    test "variables are rendered into the instructions", %{nurse: nurse} do
      published!()
      draft = draft!("Check {{clinician}} against {{ board }}.")

      run = try!(nurse, draft, %{variables: %{"clinician" => "RN-1", "board" => "Board A"}})
      assert {:ok, :completed} = step(run)

      [request] = ScriptedModel.requests()
      system = for %{role: :system} = m <- request.messages, do: text(m)
      assert Enum.join(system) =~ "Check RN-1 against Board A."
    end

    test "a variable with no value is refused before any run or model call", %{nurse: nurse} do
      published!()
      draft = draft!("Check {{clinician}} against {{board}}.")

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.start_run(
                 @agent,
                 "x",
                 %{mode: :eval, agent_version_id: draft.id, variables: %{"clinician" => "RN-1"}},
                 actor: nurse
               )

      assert Exception.message(error) =~ "gives no value for board"
      assert Ash.read!(Run) == []
      assert ScriptedModel.requests() == []
    end
  end

  describe "instruction variables" do
    test "are named, checked and rendered" do
      text = "Check {{clinician}} against {{ board }}, then {{clinician}} again."
      assert Definition.variables(text) == ["clinician", "board"]
      assert Definition.missing_variables(text, %{"board" => "A"}) == ["clinician"]

      assert Definition.render(text, %{"clinician" => "RN-1", "board" => "A"}) ==
               "Check RN-1 against A, then RN-1 again."

      assert Definition.render("Keep {{unset}}.", %{}) == "Keep {{unset}}."
      assert Definition.variables("No placeholders, just {braces}.") == []
    end
  end

  describe "a step" do
    test "an answer is cast to the output type and completes the run", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse)

      assert {:ok, :completed} = step(run)

      run = reload(run)
      assert run.status == :completed
      assert run.output == %{"value" => %{"missing" => 0}}
      assert %{step_count: 1, step_seq: 1, budget_spent: 48} = run
      assert run.prompt_fingerprint

      assert [%{seq: 1, role: :assistant, prompt_fingerprint: fingerprint}] = steps(run)
      assert fingerprint == run.prompt_fingerprint

      assert [request] = ScriptedModel.requests()
      assert request.caller == "run:#{run.id}:1"

      assert Enum.sort(request.tools) ==
               Enum.sort([
                 @read,
                 @in_run,
                 @record,
                 "credential_check_record_reviewed",
                 "credential_check_notify_board"
               ])
    end

    test "a tool call refused at request time answers the model with what would fix it",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools,
         [
           {"call_bad", @record, %{"input" => %{"licence_number" => "RN-1", "shoe_size" => 9}}}
         ]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)

      # The invocation is requested and refused in the same step: no approval waits.
      assert {:ok, :waiting} = step(run)

      [row] = invocations(run)
      assert {row.status, row.failure_class} == {:rejected, :rejected}
      assert why(row) =~ "shoe_size is not an input"

      # Its next model turn reads the field and the message.
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      [tool] = for(%{role: :tool} = message <- second.messages, do: message)
      assert tool.tool_call_id == "call_bad"

      assert Jason.decode!(text(tool)) == %{
               "error" => "not run: rejected",
               "code" => row.error_code,
               "errors" => [
                 %{
                   "path" => "shoe_size",
                   "message" => "shoe_size is not an input of record"
                 }
               ]
             }
    end

    # A model can send `\\u0000` inside a tool call's JSON arguments, which decodes to a NUL
    # that PostgreSQL cannot store: the request is refused like any argument that does not
    # fit, the run keeps going, and the model is told what to fix.
    test "a tool call whose arguments hold a NUL is refused at request time; the run continues",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_nul", "RN-" <> <<0>> <> "1")]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)

      assert {:ok, :waiting} = step(run)

      [row] = invocations(run)
      assert {row.status, row.failure_class} == {:rejected, :rejected}
      assert why(row) =~ "licence_number contains a NUL character"
      # Stored with the NUL marked as text, so the refusal itself could be recorded.
      assert row.args["licence_number"] == "RN-\\u00001"

      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      [tool] = for(%{role: :tool} = message <- second.messages, do: message)
      assert tool.tool_call_id == "call_nul"
      assert %{"error" => "not run: rejected", "errors" => [error]} = Jason.decode!(text(tool))
      assert error["path"] == "licence_number"
      assert error["message"] =~ "send the call again without it"
    end

    test "a NUL in a key or a nested value of a tool call's arguments is refused, and named",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools,
         [
           {"call_nest", @record,
            %{
              "input" => %{
                "licence_number" => "RN-1",
                "clinician_name" => "SYNTHETIC Dana Reyes",
                "extra" => %{"deep" => ["ok", "bad" <> <<0>>], ("k" <> <<0>>) => 1}
              }
            }}
         ]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)

      [row] = invocations(run)
      assert {row.status, row.failure_class} == {:rejected, :rejected}
      assert why(row) =~ "NUL character"
      assert why(row) =~ "extra.deep.1" or why(row) =~ "extra.k"
      refute inspect(row.args) =~ <<0>>
      refute inspect(row.rejection_details) =~ <<0>>

      assert {:ok, :completed} = step(run)
    end

    test "a NUL in a model's answer is kept visibly, not dropped, and the run completes",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~S({"recorded": "a\u0000b"})}])
      run = start!(nurse)

      assert {:ok, :completed} = step(run)

      stored = Enum.map_join(steps(run), fn step -> inspect(step.parts) end)
      refute stored =~ "ab"
      assert stored =~ "\\u0000"
      refute inspect(reload(run).output) =~ <<0>>
    end

    test "a NUL in the id of a call to an offered governed tool does not fail the run",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_" <> <<0>> <> "1", "RN-1")]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)

      assert {:ok, :waiting} = step(run)

      # The id is kept as the journal keeps it: marked, never dropped.
      assert [%{tool_call_id: "call_\\u00001"}] = invocations(run)
    end

    test "a NUL in a tool call's name or id does not fail the run", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_" <> <<0>> <> "1", "no_such_" <> <<0>> <> "tool", %{"input" => %{}}}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)

      assert {:ok, outcome} = step(run)
      assert outcome != :failed
      assert %{status: status} = reload(run)
      assert status != :failed
    end

    # A step write refused by the database fails the run, and the run says why without
    # its log: the error's kind and SQLSTATE condition, never its message.
    test "a refused step write fails the run with its cause recorded", %{nurse: nurse} do
      Repo.query!("""
      CREATE FUNCTION refuse_sentinel_step() RETURNS trigger AS $$
      BEGIN
        IF NEW.parts::text LIKE '%SYNTHETIC-REFUSE-STEP%' THEN
          RAISE EXCEPTION 'refused by test trigger' USING ERRCODE = '22P05';
        END IF;
        RETURN NEW;
      END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_sentinel_step BEFORE INSERT ON agent_steps
      FOR EACH ROW EXECUTE FUNCTION refuse_sentinel_step()
      """)

      ScriptedModel.script!([{:text, "SYNTHETIC-REFUSE-STEP"}])
      run = start!(nurse)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, :failed} = step(run)
        end)

      assert %{status: :failed, failure_class: :permanent, error_code: code} = reload(run)
      assert code == "error: Postgrex.Error untranslatable_character"
      assert log =~ "agent run #{run.id}: step write refused"
      assert log =~ "refused by test trigger"
    end

    test "a governed call is an invocation the run waits for; its recorded result is what the model reads",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:text, ~s({"recorded": 1})}
      ])

      run = start!(nurse)

      assert {:ok, :waiting} = step(run)

      assert %{status: :waiting, blocked_on: :tools, step_count: 1, tool_call_count: 1} =
               reload(run)

      assert [row] = invocations(run)
      assert row.invocation_key == "run:#{run.id}:1:call_a"
      assert {row.run_id, row.step_seq, row.tool_call_id} == {run.id, 1, "call_a"}
      assert row.kind == :tool_call

      # The host built the pre-check actor from a row carrying the run's lineage.
      run_id = run.id
      assert_received {:precheck_request, %{run_id: ^run_id, kind: :tool_call}}
      assert row.status == :ready
      assert row.executing_principal == %{type: :person, id: nurse.id}
      assert row.args == %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}

      # Nothing to do while the invocation is open: no claim, no model call.
      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)
      assert length(ScriptedModel.requests()) == 1

      execute!(row)
      assert needs_step?(run)

      assert {:ok, :completed} = step(run)
      assert reload(run).output == %{"value" => %{"recorded" => 1}}

      assert [%{role: :assistant}, %{role: :tool}, %{role: :assistant}] = steps(run)

      [_first, second] = ScriptedModel.requests()
      assert tool_results(second) == ["call_a"]
      assert second.caller == "run:#{run.id}:3"

      [check] = Ash.read!(CredentialCheck, actor: nurse)
      assert second.messages |> Enum.find(&(&1.role == :tool)) |> text() =~ check.id
    end

    test "a worker that dies after two tools completed: the next step reuses both results",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1"), record_call("call_b", "RN-2")]},
        {:die, :worker_killed},
        {:text, ~s({"recorded": 2})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      Enum.each(invocations(run), &execute!/1)

      # The worker dies during its model call, after it recorded the two results.
      {pid, ref} = spawn_monitor(fn -> step(run) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :worker_killed}, 5_000

      assert %{status: :running, step_seq: 3} = reload(run)
      refute needs_step?(run)

      # Its lease expires; the run is queued again and steps.
      expire_lease!(run)
      assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
      assert {:ok, :completed} = step(run)

      # Both invocations ran once; neither was requested or run again.
      assert [%{attempt_count: 1, status: :succeeded}, %{attempt_count: 1, status: :succeeded}] =
               invocations(run)

      assert length(Ash.read!(CredentialCheck, actor: nurse)) == 2

      # The killed call and its repeat are the same request, under the same name.
      [_first, killed, repeated] = ScriptedModel.requests()
      assert killed.caller == repeated.caller
      assert killed.messages == repeated.messages
      assert tool_results(repeated) == ["call_a", "call_b"]

      assert [:assistant, :tool, :tool, :assistant] = Enum.map(steps(run), & &1.role)
    end

    test "a worker that dies after the model answered leaves the turn counted", %{nurse: nurse} do
      counts = fn die? ->
        ScriptedModel.script!([
          {:tools, [{"call_r", @in_run, %{"input" => %{}}}, record_call("call_a", "RN-#{die?}")]},
          {:text, ~s({"missing": 0})}
        ])

        run = Domain.start_run!(@agent, "SYNTHETIC", actor: nurse)

        if die? do
          Application.put_env(:ash_agent, :die_reading_in_run, true)
          on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_in_run) end)
          {pid, ref} = spawn_monitor(fn -> step(run) end)
          assert_receive {:DOWN, ^ref, :process, ^pid, reason} when reason != :normal, 5_000
          assert %{step_count: 1, tool_call_count: 2} = reload(run)
          expire_lease!(run)
          Domain.recover_run!(reload(run), machinery())
        end

        assert {:ok, :waiting} = step(run)
        Enum.each(invocations(run), &execute!/1)
        assert {:ok, :completed} = step(run)
        Map.take(reload(run), [:step_count, :tool_call_count])
      end

      published!()
      assert counts.(false) == %{step_count: 2, tool_call_count: 2}
      assert counts.(true) == %{step_count: 2, tool_call_count: 2}
    end

    test "a stale append is refused", %{nurse: nurse} do
      run = start!(nurse)

      {:ok, first} = Stepper.claim(Stepper.due(Run, run.id, machinery()) |> elem(1), machinery())
      expire_lease!(run)
      Domain.recover_run!(reload(run), machinery())
      {:ok, second} = Stepper.claim(reload(run), machinery())
      assert second.lease_epoch == first.lease_epoch + 1

      stale = %{epoch: first.lease_epoch, outcome: :running, steps: [user_text("late")]}

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Domain.record_step(first, stale, machinery())

      assert steps(run) == []

      assert {:ok, %{step_seq: 1}} =
               Domain.record_step(second, %{stale | epoch: second.lease_epoch}, machinery())
    end

    test "claims that came to nothing are counted until a turn is recorded", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse)
      assert run.claims_since_turn == 0

      # Two workers took it and died. Queuing it again and pausing it are no progress, and
      # neither is a message that is not the model's.
      for count <- 1..2 do
        {:ok, claimed} = Stepper.claim(reload(run), machinery())
        assert claimed.claims_since_turn == count

        note = %{epoch: claimed.lease_epoch, outcome: :running, steps: [user_text("note")]}
        assert Domain.record_step!(claimed, note, machinery()).claims_since_turn == count

        expire_lease!(run)
        assert Domain.recover_run!(reload(run), machinery()).claims_since_turn == count
        Domain.pause_run!(reload(run), actor: nurse)
        assert Domain.resume_run!(reload(run), actor: nurse).claims_since_turn == count
      end

      assert {:ok, :completed} = step(run)
      assert reload(run).claims_since_turn == 0
    end

    test "a duplicate job makes one model call", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 9})}])
      run = start!(nurse)

      # Two jobs that read the run before either claimed it: one claims.
      {:ok, read} = Stepper.due(Run, run.id, machinery())
      assert {:ok, %{status: :running}} = Stepper.claim(read, machinery())
      assert {:error, :not_claimable} = Stepper.claim(read, machinery())

      # A job after the step finished finds nothing to do.
      expire_lease!(run)
      Domain.recover_run!(reload(run), machinery())
      assert {:ok, :completed} = step(run)
      assert {:ok, :skipped} = step(run)

      assert length(ScriptedModel.requests()) == 1
      assert reload(run).output == %{"value" => %{"missing" => 0}}
    end

    test "an answer that does not cast is repaired up to max_repairs, then the run fails as rejected",
         %{nurse: nurse} do
      Application.put_env(:ash_agent, :check_reader_output, :integer)
      ScriptedModel.script!([{:text, "many"}, {:text, "still many"}, {:text, "7"}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert %{repair_count: 1} = reload(run)
      assert {:ok, :failed} = step(run)

      assert %{status: :failed, failure_class: :rejected, error_code: "output_uncastable"} =
               reload(run)

      assert [_first, second] = ScriptedModel.requests()
      assert %{role: :user} = repair = List.last(second.messages)
      assert text(repair) =~ "could not be read as integer"
      assert [:assistant, :user, :assistant] = Enum.map(steps(run), & &1.role)
    end

    test "an in-loop read runs as the executing actor, and the next step continues",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-VISIBLE"})

      Ash.Seed.seed!(CredentialCheck, %{
        licence_number: "RN-HIDDEN",
        restricted_to: "someone-else"
      })

      ScriptedModel.script!([{:tools, [{"call_r", @read, %{}}]}, {:text, ~s({"seen": 1})}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [%{role: :assistant}, %{role: :tool, parts: [result]}] = steps(run)
      assert result["content"] =~ "RN-VISIBLE"
      refute result["content"] =~ "RN-HIDDEN"
      assert invocations(run) == []

      assert {:ok, :completed} = step(run)
    end

    test "a target its domain exposes as an ash_ai tool is offered as that tool",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-IN-RUN"})
      ScriptedModel.script!([{:tools, [{"call_r", @in_run, %{}}]}, {:text, ~s({"seen": 1})}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)

      [request | _] = ScriptedModel.requests()
      spec = Enum.find(request.specs, &(&1.name == @in_run))
      assert spec.description =~ "as an agent run sees them"
      # The domain shows the action's inputs and none of the query controls.
      refute Map.has_key?(
               spec.parameter_schema["properties"] || spec.parameter_schema[:properties],
               :filter
             )

      assert "credential_check_read" in request.tools

      # The read ran in the loop with the run in its context.
      assert [%{role: :assistant}, %{role: :tool, parts: [result]}] = steps(run)
      assert result["content"] =~ "RN-IN-RUN"
      assert invocations(run) == []
    end

    test "a read run again after its worker died runs with the run in its context",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-IN-RUN"})
      ScriptedModel.script!([{:tools, [{"call_r", @in_run, %{}}]}, {:text, ~s({"seen": 1})}])
      run = start!(nurse)

      # The worker dies after the model's call is recorded, before the read's result is.
      Application.put_env(:ash_agent, :die_reading_in_run, true)
      on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_in_run) end)
      assert catch_exit(step(run)) == :worker_killed
      assert [%{role: :assistant}] = steps(run)

      expire_lease!(run)
      assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
      assert {:ok, :completed} = step(run)

      assert [%{role: :assistant}, %{role: :tool, parts: [result]}, %{role: :assistant}] =
               steps(run)

      assert result["content"] =~ "RN-IN-RUN"
      refute result["content"] =~ "only inside an agent run"
      # One model call for the turn that called the read, one for the answer.
      assert length(ScriptedModel.requests()) == 2
    end

    test "a pinned version whose tools drifted fails the run closed, with no model call",
         %{nurse: nurse} do
      run = start!(nurse)
      version = Domain.get_agent_version!(run.agent_version_id)
      toolset = Enum.map(version.toolset, &Map.put(&1, "target_digest", "earlier"))

      {1, _} =
        Repo.update_all(
          from(v in "agent_versions", where: v.id == type(^version.id, Ecto.UUID)),
          set: [toolset: toolset]
        )

      assert {:ok, :failed} = step(run)

      assert %{status: :failed, failure_class: :permanent, error_code: "definition_drift"} =
               reload(run)

      assert ScriptedModel.requests() == []
    end

    test "a principal with no authority now fails the run as denied", %{nurse: nurse} do
      run = start!(nurse)
      ExecutionIdentity.revoke(nurse.id)

      assert {:ok, :failed} = step(run)

      assert %{failure_class: :denied, error_code: "no_authority: revoked"} = reload(run)
    end

    test "a run that has made max_steps model calls waits on its limit", %{nurse: nurse} do
      run = start!(nurse)

      {1, _} =
        Repo.update_all(
          from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
          set: [step_count: 6]
        )

      assert {:ok, :waiting} = step(run)
      assert %{status: :waiting, blocked_on: :limit, error_code: "max_steps"} = reload(run)
      refute needs_step?(run)
    end
  end

  describe "the token budget" do
    defp set_budget!(run, fields) do
      {1, _} =
        Repo.update_all(from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
          set: fields
        )

      reload(run)
    end

    defp claimed!(run) do
      {:ok, claimed} = Stepper.claim(reload(run), machinery())
      claimed
    end

    defp hold(run, epoch, tokens), do: %{run_id: run.id, epoch: epoch, tokens: tokens}

    test "a step holds what is left before its call and settles what the call used",
         %{nurse: nurse} do
      ScriptedModel.script!([{:die, :worker_killed}, {:text, ~s({"missing": 0})}])
      run = start!(nurse)

      # The worker dies during its call: the hold it took first is still on the run.
      {pid, ref} = spawn_monitor(fn -> step(run) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :worker_killed}, 5_000

      died = reload(run)
      assert %{budget_reserved: 10_000, budget_spent: 0} = died
      assert died.budget_holds == %{"#{run.id}:#{died.lease_epoch}" => 10_000}

      # The next lease releases it when it holds its own, and settles its call.
      expire_lease!(run)
      Domain.recover_run!(reload(run), machinery())
      assert {:ok, :completed} = step(run)

      assert %{budget_spent: 48, budget_reserved: 0, budget_holds: holds} = reload(run)
      assert holds == %{}
    end

    test "a hold is refused past the limit, and two holds read from one row cannot both be written",
         %{nurse: nurse} do
      run = start!(nurse) |> claimed!()
      epoch = run.lease_epoch

      assert {:error, %Ash.Error.Invalid{errors: [%AshAgent.Run.BudgetExhausted{} = error]}} =
               Domain.reserve_budget(run, hold(run, epoch, 10_001), machinery())

      assert error.reason == :budget
      assert error.available == 10_000

      assert {:ok, %{budget_reserved: 6_000}} =
               Domain.reserve_budget(run, hold(run, epoch, 6_000), machinery())

      # A second reservation from the same reading loses to the first.
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Domain.reserve_budget(run, hold(run, epoch, 6_000), machinery())

      # Read again, it is refused: 6_000 more would pass the limit.
      assert {:error, %Ash.Error.Invalid{errors: [%AshAgent.Run.BudgetExhausted{}]}} =
               Domain.reserve_budget(reload(run), hold(run, epoch, 6_000), machinery())

      assert %{budget_reserved: 6_000, budget_spent: 0} = reload(run)
    end

    test "a worker whose lease was taken over holds nothing, and what its call used is still recorded",
         %{nurse: nurse} do
      first = start!(nurse) |> claimed!()
      {:ok, held} = AshAgent.Run.Budget.reserve(first, machinery())

      expire_lease!(first)
      Domain.recover_run!(reload(first), machinery())
      second = claimed!(first)

      # The first worker, still on its old lease, cannot hold anything more.
      assert {:error, :superseded} = AshAgent.Run.Budget.reserve(first, machinery())

      # The second lease releases the first's hold when it takes its own.
      assert {:ok, second} = AshAgent.Run.Budget.reserve(second, machinery())
      assert second.budget_holds == %{"#{first.id}:#{second.lease_epoch}" => 10_000}

      # The first call still settles: what it used is recorded, and the second's hold stays.
      AshAgent.Run.Budget.settle(held, %{prompt_tokens: 25, output_tokens: 5}, machinery())

      assert %{budget_spent: 30, budget_reserved: 10_000, budget_holds: holds} = reload(first)
      assert Map.keys(holds) == ["#{first.id}:#{second.lease_epoch}"]
    end

    test "a run with nothing left waits on its budget, with no model call, until it is extended",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse) |> set_budget!(budget_limit: 48, budget_spent: 48)

      assert {:ok, :waiting} = step(run)

      assert %{status: :waiting, blocked_on: :budget, error_code: "token_budget"} =
               reload(run)

      refute needs_step?(run)
      assert ScriptedModel.requests() == []

      assert %{status: :queued, blocked_on: nil, error_code: nil, budget_limit: 1_048} =
               Domain.extend_run!(reload(run), 1_000, machinery())

      assert needs_step?(run)
      assert {:ok, :completed} = step(run)
      assert %{budget_spent: 96, budget_reserved: 0} = reload(run)
    end

    test "a call that uses more than was left is recorded; the run then waits on its budget",
         %{nurse: nurse} do
      Application.put_env(:ash_agent, :check_reader_output, :integer)
      ScriptedModel.script!([{:text, "many"}, {:text, "7"}])
      run = start!(nurse) |> set_budget!(budget_limit: 40)

      # The repair turn queues the run; the call used 48 of 40.
      assert {:ok, :queued} = step(run)
      assert %{budget_spent: 48, budget_reserved: 0} = reload(run)

      assert {:ok, :waiting} = step(run)
      assert %{status: :waiting, blocked_on: :budget} = reload(run)
      assert length(ScriptedModel.requests()) == 1
    end

    test "extending a running run raises its limit; a finished run cannot be extended",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse) |> claimed!()

      assert %{status: :running, budget_limit: 10_500} =
               Domain.extend_run!(run, 500, machinery())

      Domain.request_run_cancel!(reload(run), actor: nurse)

      assert {:error, %Ash.Error.Invalid{} = error} =
               Domain.extend_run(reload(run), 500, machinery())

      assert Exception.message(error) =~ "only an unfinished run's budget can be extended"
    end
  end

  describe "cancelling" do
    test "cancels the run's tool calls that have not started; what ran stays", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1"), record_call("call_b", "RN-2")]}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      [ran, waiting] = invocations(run)
      execute!(ran)

      assert %{status: :cancelled} = Domain.request_run_cancel!(reload(run), actor: nurse)

      assert [%{status: :succeeded}, %{status: :cancelled}] = invocations(run)
      assert waiting.id == List.last(invocations(run)).id
      assert length(Ash.read!(CredentialCheck, actor: nurse)) == 1

      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)
    end
  end

  describe "a run that moved once its model call was recorded" do
    # The answer is recorded, then what it used is settled, then the run moves on. `fun` runs
    # between the first and the second, as another process could.
    defp before_settling(run, fun) do
      name = "before-settling-#{run.id}"

      :telemetry.attach(
        name,
        [:ash, :domain, :update, :start],
        fn _event, _measurements, metadata, _config ->
          if metadata[:action] == :settle do
            :telemetry.detach(name)
            fun.()
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(name) end)
    end

    test "cancelled: the step ends superseded, and what the call used is still charged", %{
      nurse: nurse
    } do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse)
      before_settling(run, fn -> Domain.request_run_cancel!(reload(run), actor: nurse) end)

      assert {:ok, :superseded} = step(run)
      assert %{status: :cancelled, output: nil, budget_reserved: 0} = run = reload(run)
      assert run.budget_spent > 0
    end

    for budget <- [10_000, nil] do
      test "cancelled during the call, with a budget of #{inspect(budget)}: what it used is recorded",
           %{nurse: nurse} do
        run = start!(nurse)
        set_budget!(run, budget_limit: unquote(budget))
        cancel = fn -> Domain.request_run_cancel!(reload(run), actor: nurse) end
        ScriptedModel.script!([{:during, cancel, {:text, ~s({"missing": 0})}}])

        assert {:ok, :superseded} = step(run)

        assert %{status: :cancelled, budget_reserved: 0, budget_spent: 48} = run = reload(run)
        assert {run.prompt_tokens_used, run.output_tokens_used} == {40, 8}
        assert steps(run) == []
      end
    end

    test "taken over during the call: what it used is recorded, and no tool it asked for runs", %{
      nurse: nurse
    } do
      run = start!(nurse)

      take_over = fn ->
        expire_lease!(run)
        run |> reload() |> Domain.recover_run!(machinery()) |> Stepper.claim(machinery())
      end

      reads = {:tools, [{"read_1", @in_run, %{}}, record_call("call_a", "RN-1")]}
      ScriptedModel.script!([{:during, take_over, reads}])
      Application.put_env(:ash_agent, :die_reading_in_run, true)
      on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_in_run) end)

      assert {:ok, :superseded} = step(run)

      assert %{status: :running, lease_epoch: 2, step_count: 0} = run = reload(run)
      assert {run.prompt_tokens_used, run.output_tokens_used, run.budget_spent} == {40, 8, 48}
      assert Application.get_env(:ash_agent, :die_reading_in_run)
      assert invocations(run) == []
      assert steps(run) == []
    end

    test "taken over: the step writes nothing under the other worker's lease", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse)

      before_settling(run, fn ->
        run
        |> reload()
        |> Ash.Seed.update!(%{lease_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)})
        |> Domain.recover_run!(machinery())
        |> Stepper.claim(machinery())
      end)

      assert {:ok, :superseded} = step(run)
      assert %{status: :running, output: nil, lease_epoch: 2} = reload(run)
    end
  end

  describe "taint" do
    @notify "AshAgent.Test.CredentialCheck.notify_board"
    @written "AshAgent.Test.CredentialCheck.record"

    test "a run is tainted once a call that reaches outside has answered it, and no sooner",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:tools,
         [
           {"call_b", "credential_check_notify_board",
            %{"input" => %{"licence_number" => "RN-1"}}}
         ]},
        {:text, ~s({"recorded": 1})}
      ])

      fixtures = %{@written => %{"value" => %{"id" => "c-1"}}, @notify => %{"value" => true}}
      run = start_unlive!(nurse, :eval, fixtures)
      refute run.tainted?

      # A call that stays inside answers it: not tainted.
      assert {:ok, :waiting} = step(run)
      [inside] = invocations(run)
      execute!(inside)
      assert {:ok, :waiting} = step(run)
      refute reload(run).tainted?

      # The call that reaches outside is answered, and the next step records it.
      [_inside, outside] = invocations(run)
      execute!(outside)
      assert {:ok, :completed} = step(run)
      assert reload(run).tainted?
    end

    test "a run that never leaves the application is not tainted", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:text, ~s({"recorded": 1})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      [row] = invocations(run)
      execute!(row)
      assert {:ok, :completed} = step(run)
      refute reload(run).tainted?
    end
  end

  describe "a run that is not live" do
    @recorded "AshAgent.Test.CredentialCheck.record"

    defp start_unlive!(nurse, mode, fixtures) do
      published!()

      Domain.start_run!(
        @agent,
        "SYNTHETIC: what is missing for clinician RN-1?",
        %{mode: mode, fixtures: fixtures},
        actor: nurse
      )
    end

    test "an eval run's tool call is answered from its fixture, and its target never runs",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:text, ~s({"recorded": 1})}
      ])

      fixture = %{"value" => %{"id" => "SYNTHETIC-CHECK-1"}}
      run = start_unlive!(nurse, :eval, %{@recorded => fixture})
      assert run.mode == :eval

      assert {:ok, :waiting} = step(run)
      assert [%{mode: :eval, status: :ready} = row] = invocations(run)

      # Never claimed: no lease, no attempt, no lease token.
      assert {:error, :not_claimable} = Executor.claim(row, machinery())
      assert {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())

      assert [done] = invocations(run)
      assert %{status: :succeeded, simulated: true, result: ^fixture} = done
      assert {done.lease_epoch, done.attempt_count, done.lease_token_digest} == {0, 0, nil}
      assert Ash.read!(CredentialCheck, actor: nurse) == []

      assert {:ok, :completed} = step(run)
      [_first, second] = ScriptedModel.requests()
      assert second.messages |> Enum.find(&(&1.role == :tool)) |> text() =~ "SYNTHETIC-CHECK-1"
    end

    test "a shadow run's call its fixtures do not answer fails as no_fixture, and asks no one to approve it",
         %{nurse: nurse} do
      reviewed = %{
        "input" => %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}
      }

      ScriptedModel.script!([
        {:tools, [{"call_a", "credential_check_record_reviewed", reviewed}]}
      ])

      run = start_unlive!(nurse, :shadow, %{})
      assert {:ok, :waiting} = step(run)

      assert [%{mode: :shadow, status: :ready, approval_mode: :confirm} = row] = invocations(run)
      assert {row.approval_digest, row.approval_expires_at} == {nil, nil}

      assert {:ok, :failed} = Executor.execute(Invocation, row.id, machinery())

      assert [%{status: :failed, simulated: true, failure_class: :permanent} = done] =
               invocations(run)

      assert {done.error_code, done.result, done.lease_epoch} == {"no_fixture", nil, 0}
      assert Ash.read!(CredentialCheck, actor: nurse) == []
      assert needs_step?(run)
    end

    # An eval run waiting on one call whose effects snapshot declares `need`, which the
    # run's fixtures answer.
    defp waiting_on_a_need(nurse, need) do
      fixture = %{"value" => %{"id" => "SYNTHETIC-CHECK-1"}}
      ScriptedModel.script!([{:tools, [record_call("call_a", "RN-1")]}])
      run = start_unlive!(nurse, :eval, %{@recorded => fixture})
      assert {:ok, :waiting} = step(run)
      [row] = invocations(run)

      AshAgent.Test.Repo.query!(
        "UPDATE invocations SET effects = effects || jsonb_build_object('needs', jsonb_build_array($2::text)) WHERE id = $1",
        [Ecto.UUID.dump!(row.id), need]
      )

      {run, row, fixture}
    end

    test "a call whose declared need nothing provides fails as not_provided", %{nurse: nurse} do
      {run, row, _fixture} = waiting_on_a_need(nurse, "clock")

      assert {:ok, :failed} = Executor.execute(Invocation, row.id, machinery())

      assert [%{status: :failed, simulated: true, failure_class: :denied} = done] =
               invocations(run)

      assert {done.error_code, done.result, done.lease_epoch} == {"not_provided", nil, 0}

      assert %{"errors" => [%{"message" => "need :clock of " <> _}]} =
               Ash.load!(done, [:rejection_details], authorize?: false).rejection_details

      assert needs_step?(run)
    end

    test "a call whose declared need is provided is answered from the fixtures", %{nurse: nurse} do
      {run, row, fixture} = waiting_on_a_need(nurse, "clock")

      AshAgent.Provide.with(%{clock: fn -> ~U[2026-01-01 00:00:00Z] end}, fn ->
        assert {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())
      end)

      assert [%{status: :succeeded, result: ^fixture}] = invocations(run)
      assert Ash.read!(CredentialCheck, actor: nurse) == []
    end

    test "a request outside a run is live, and a live run's calls run as before", %{nurse: nurse} do
      ScriptedModel.script!([{:tools, [record_call("call_a", "RN-1")]}])
      run = start!(nurse)
      assert run.mode == :live

      assert {:ok, :waiting} = step(run)
      assert [%{mode: :live, simulated: false} = row] = invocations(run)
      execute!(row)
      assert [_check] = Ash.read!(CredentialCheck, actor: nurse)
    end

    test "only a read that stays inside may run for a run that is not live" do
      read = %{"read_only" => true, "open_world" => false}

      assert AshAgent.Invocation.Changes.Claim.runs?(%{mode: :eval, effects: read})

      refute AshAgent.Invocation.Changes.Claim.runs?(%{
               mode: :eval,
               effects: %{read | "open_world" => true}
             })

      refute AshAgent.Invocation.Changes.Claim.runs?(%{
               mode: :shadow,
               effects: %{read | "read_only" => false}
             })

      assert AshAgent.Invocation.Changes.Claim.runs?(%{mode: :live, effects: %{}})
    end
  end

  describe "an empty turn" do
    # A turn with no tool call and no text cannot be an answer: the model was, as far as the
    # run can tell, still working. It is called again before the answer-repair path, which
    # would tell it to answer with text, and each retry is a repair of the version's budget.

    defp empty_events(run_id) do
      :telemetry.attach(
        "empty-turn-#{run_id}",
        [:ash_agent, :run, :empty_turn],
        fn _event, measurements, metadata, test ->
          send(test, {:empty_turn, measurements, metadata})
        end,
        self()
      )

      on_exit(fn -> :telemetry.detach("empty-turn-#{run_id}") end)
    end

    defp three_repairs!(nurse) do
      published!()
      draft = draft!("Answer in one line.", %{max_repairs: 3, max_steps: 10})
      try!(nurse, draft)
    end

    test "the single retry carries a nudge naming the problem, and the run carries on", %{
      nurse: nurse
    } do
      ScriptedModel.script!([{:empty, :tool_calls}, {:text, ~s({"missing": 0})}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert %{status: :queued, repair_count: 1} = reload(run)
      assert {:ok, :completed} = step(run)

      assert [first, second] = ScriptedModel.requests()
      assert length(second.messages) == length(first.messages) + 1
      assert %{role: :user} = nudge = List.last(second.messages)
      assert text(nudge) =~ "no tool call and no text"
      refute text(nudge) =~ "could not be read as"
      assert reload(run).output == %{"value" => %{"missing" => 0}}
      assert [:user, :assistant] = Enum.map(steps(run), & &1.role)
    end

    test "earlier retries repeat the call unchanged, and only the last one adds the nudge", %{
      nurse: nurse
    } do
      ScriptedModel.script!([
        {:empty, :tool_calls},
        {:empty, :tool_calls},
        {:empty, :tool_calls},
        {:text, ~s({"missing": 0})}
      ])

      run = three_repairs!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)
      assert {:ok, :completed} = step(run)

      assert [one, two, three, four] = ScriptedModel.requests()
      assert two.messages == one.messages
      assert three.messages == one.messages
      assert length(four.messages) == length(one.messages) + 1
      assert text(List.last(four.messages)) =~ "no tool call and no text"
      # The empty turns are not recorded; the nudge and the answer are.
      assert [:user, :assistant] = Enum.map(steps(run), & &1.role)
    end

    test "past the budget the run fails as empty_turn, not as an uncastable answer", %{
      nurse: nurse
    } do
      ScriptedModel.script!([{:empty, :tool_calls}, {:empty, :tool_calls}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :failed} = step(run)

      assert %{status: :failed, failure_class: :rejected, error_code: "empty_turn"} = reload(run)
    end

    test "an empty turn that reports stop is handled the same way: the run cannot tell them apart",
         %{nurse: nurse} do
      ScriptedModel.script!([{:empty, :stop}, {:empty, :stop}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :failed} = step(run)
      assert %{error_code: "empty_turn"} = reload(run)
    end

    test "a text answer that does not cast is still repaired as an answer", %{nurse: nurse} do
      Application.put_env(:ash_agent, :check_reader_output, :integer)
      ScriptedModel.script!([{:text, "many"}, {:text, "still many"}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :failed} = step(run)
      assert %{error_code: "output_uncastable"} = reload(run)
    end

    test "every retried call is counted: tokens, model calls and the repair", %{nurse: nurse} do
      ScriptedModel.script!([{:empty, :tool_calls}, {:empty, :tool_calls}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert %{prompt_tokens_used: 40, output_tokens_used: 8, repair_count: 1} = reload(run)
      assert {:ok, :failed} = step(run)
      assert %{prompt_tokens_used: 80, output_tokens_used: 16, tool_call_count: 0} = reload(run)
    end

    test "each empty turn emits an event saying what became of it", %{nurse: nurse} do
      ScriptedModel.script!([{:empty, :tool_calls}, {:empty, :tool_calls}])
      run = start!(nurse)
      empty_events(run.id)

      assert {:ok, :queued} = step(run)

      assert_receive {:empty_turn, %{count: 1, output_tokens: 8},
                      %{run_id: run_id, action: :nudge, repairs: 1}}

      assert run_id == run.id

      assert {:ok, :failed} = step(run)
      assert_receive {:empty_turn, %{count: 1}, %{run_id: ^run_id, action: :failed, repairs: 1}}
    end

    test "a run whose model answers with a tool call after an empty turn goes on to its tools",
         %{nurse: nurse} do
      ScriptedModel.script!([{:empty, :tool_calls}, {:tools, [record_call("call-1", "RN-1")]}])
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :waiting} = step(run)
      assert [%{status: status}] = invocations(run)
      assert status in [:ready, :succeeded]
    end

    # The three fixes meet here: a tool call holding a NUL is refused (it never fails the run),
    # an empty turn is retried (it never counts as an answer), and neither disturbs the other.
    test "a refused NUL call, then an empty turn, then the answer: the run completes", %{
      nurse: nurse
    } do
      ScriptedModel.script!([
        {:tools, [record_call("call_nul", "RN-" <> <<0>> <> "1")]},
        {:empty, :tool_calls},
        {:text, ~s({"missing": 0})}
      ])

      run = start!(nurse)

      assert {:ok, :waiting} = step(run)
      [row] = invocations(run)
      assert {row.status, row.failure_class} == {:rejected, :rejected}
      assert row.args["licence_number"] == "RN-\\u00001"

      # The model reads the refusal, then returns an empty turn: it is called again, once.
      assert {:ok, :queued} = step(run)
      assert %{status: :queued, repair_count: 1} = reload(run)
      assert {:ok, :completed} = step(run)

      assert [first, second, third] = ScriptedModel.requests()
      assert length(second.messages) == length(first.messages) + 2
      [tool] = for(%{role: :tool} = message <- second.messages, do: message)
      assert tool.tool_call_id == "call_nul"
      assert %{"error" => "not run: rejected"} = Jason.decode!(text(tool))
      # The retry repeats the request it answered, with the nudge and nothing else added.
      assert length(third.messages) == length(second.messages) + 1
      assert text(List.last(third.messages)) =~ "no tool call and no text"
      assert reload(run).output == %{"value" => %{"missing" => 0}}
    end

    test "empty turns after a refused NUL call fail as empty_turn, and the refusal stays recorded",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [record_call("call_nul", "RN-" <> <<0>> <> "1")]},
        {:empty, :tool_calls},
        {:empty, :tool_calls}
      ])

      run = start!(nurse)

      assert {:ok, :waiting} = step(run)
      assert {:ok, :queued} = step(run)
      assert {:ok, :failed} = step(run)

      assert %{status: :failed, failure_class: :rejected, error_code: "empty_turn"} = reload(run)
      assert [%{status: :rejected, args: %{"licence_number" => "RN-\\u00001"}}] = invocations(run)
    end
  end

  defp user_text(text), do: %{role: :user, parts: [%{"type" => "text", "text" => text}]}

  test "publishing refuses an output type that names no Ash type" do
    draft = Domain.register_agent!(CheckReader)

    assert "output_type Nope.Type is not an Ash type" in Definition.publish_problems(%{
             draft
             | output_type: "Nope.Type"
           })
  end
end

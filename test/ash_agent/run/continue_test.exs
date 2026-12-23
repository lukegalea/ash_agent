# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ContinueTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Mission.Approval
  alias AshAgent.Mission.Verdict
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{Invocation, Run}

  @agent "clinic.check_reader"
  @input "SYNTHETIC: what is missing for clinician RN-1?"
  @note "SYNTHETIC: the answer ignores expired licences: check them too."

  @observed %{
    "id" => "AC-1",
    "version" => 1,
    "wording" => "SYNTHETIC: the answer says nothing is missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]
  }

  @judged %{"id" => "AC-2", "version" => 1, "wording" => "SYNTHETIC: the answer is courteous."}

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :open_lineage)
      Application.delete_env(:ash_agent, :test_done_condition)
      Application.delete_env(:ash_agent, :test_prepare)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  # A fake lineage emitter: every event goes to the test process.
  def emit(pid, event), do: send(pid, {:lineage, event})

  defp machinery, do: [actor: %{id: "machinery"}]

  defp published! do
    CheckReader
    |> Domain.register_agent!()
    |> Domain.publish_agent_version!(%{})
  end

  defp mission!(version, criteria) do
    Domain.define_mission!(
      %{
        goal_item: "SYNTHETIC-ITEM-1",
        goal_version: 1,
        criteria: criteria,
        criteria_lock: "lock-1",
        agent_key: @agent,
        agent_version_id: version.id,
        max_tool_calls: 4
      },
      actor: %{id: "author"}
    )
  end

  defp approved!(mission, person),
    do: Domain.approve_mission!(mission, Approval.digest(mission), actor: person)

  defp start!(nurse, attrs \\ %{}), do: Domain.start_run!(@agent, @input, attrs, actor: nurse)

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  defp steps(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp invocations(run),
    do: Invocation |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!()

  defp runs, do: Ash.read!(Run, authorize?: false)

  defp text(step), do: Enum.map_join(step.parts, &(&1["text"] || &1[:text] || ""))
  defp text_of(message), do: Enum.map_join(message.content, & &1.text)
  defp content(step), do: Enum.map_join(step.parts, &(&1["content"] || ""))

  defp record_call(id, licence),
    do:
      {id, "credential_check_record",
       %{"input" => %{"licence_number" => licence, "clinician_name" => "SYNTHETIC Dana Reyes"}}}

  # Everything recorded about a run: its row, its journal and its tool calls.
  defp recorded(run) do
    row = run |> reload() |> Map.drop([:__meta__, :__metadata__, :aggregates, :calculations])
    {row, Enum.map(steps(run), &Map.drop(&1, [:__meta__, :__metadata__])), invocations(run)}
  end

  defp completed!(nurse) do
    published!()
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])
    run = start!(nurse)
    assert {:ok, :completed} = step(run)
    reload(run)
  end

  @park_reason "SYNTHETIC: the licence lookup failed the same way 3 times"

  # The test runtime's prepare_messages answer: park every step for a person, or go on.
  defp park_always,
    do:
      Application.put_env(:ash_agent, :test_prepare, fn _run, _messages ->
        {:park, :needs_person, @park_reason}
      end)

  defp go_on, do: Application.delete_env(:ash_agent, :test_prepare)

  defp parked!(run) do
    park_always()
    assert {:ok, :waiting} = step(run)
    go_on()
    reload(run)
  end

  defp refusal(result) do
    assert {:error, %Ash.Error.Invalid{} = error} = result
    Exception.message(error)
  end

  describe "a completed run" do
    test "is continued in a new run that carries its conversation and the note",
         %{nurse: nurse} do
      ended = completed!(nurse)
      ended_steps = steps(ended)

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)

      assert continuation.id != ended.id
      assert continuation.run_key != ended.run_key

      assert %{
               status: :queued,
               continued_from_id: continued_from,
               agent_key: @agent,
               repair_count: 0,
               step_count: 0,
               output: nil,
               verdict: nil,
               input: nil
             } = continuation

      assert continued_from == ended.id
      assert continuation.agent_version_id == ended.agent_version_id
      assert continuation.executing_principal == %{type: :person, id: nurse.id}
      assert Ash.load!(continuation, :needs_step).needs_step

      # The ended run's input, each of its steps, then the note.
      continuation_steps = steps(continuation)
      assert [opening | rest] = continuation_steps
      assert %{seq: 1, role: :user} = opening
      assert text(opening) == @input
      assert {copied, [note]} = Enum.split(rest, length(ended_steps))

      assert Enum.map(copied, &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])) ==
               Enum.map(
                 ended_steps,
                 &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])
               )

      assert %{role: :user} = note
      assert text(note) == @note
      assert Enum.map(continuation_steps, & &1.seq) == Enum.to_list(1..length(continuation_steps))
      assert continuation.step_seq == length(continuation_steps)

      # The model sees the conversation it had, and the note as the latest turn.
      ScriptedModel.script!([{:text, ~s({"missing": 1})}])
      assert {:ok, :completed} = step(continuation)
      assert [request] = ScriptedModel.requests()

      messages =
        Enum.map(request.messages, &{&1.role, Enum.map_join(&1.content, fn c -> c.text end)})

      assert [{:user, @input}, {:assistant, ~s({"missing": 0})}, {:user, @note} | _] =
               Enum.reject(messages, fn {role, _} -> role == :system end)

      assert reload(continuation).output == %{"value" => %{"missing" => 1}}
      assert reload(ended).output == %{"value" => %{"missing" => 0}}
    end

    test "leaves the run it continues as it was: row, journal, tool calls and events",
         %{nurse: nurse} do
      published!()

      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:text, ~s({"missing": 0})}
      ])

      ended = start!(nurse)
      assert {:ok, :waiting} = step(ended)
      [row] = invocations(ended)
      {:ok, :succeeded} = AshAgent.Invocation.Executor.execute(Invocation, row.id, machinery())
      assert {:ok, :completed} = step(ended)

      before = recorded(ended)

      Application.put_env(:ash_agent, :open_lineage, {__MODULE__, :emit, [self()]})
      handler = "continue-verdict-#{System.unique_integer([:positive])}"
      test = self()

      :telemetry.attach(
        handler,
        Verdict.event(),
        fn _event, _m, meta, _ ->
          send(test, {:verdict, meta.run_id})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)

      assert recorded(ended) == before

      # One lineage event: the continuation's own START. Nothing for the run it continues.
      continuation_id = to_string(continuation.id)

      assert_received {:lineage,
                       %{"eventType" => "START", "run" => %{"runId" => ^continuation_id}}}

      refute_received {:lineage, _other}
      refute_received {:verdict, _run_id}

      # The tool call's result is in the copied journal, and nothing is asked for again.
      assert [] = invocations(continuation)
      assert Enum.count(steps(continuation), &(&1.role == :tool)) == 1
    end

    test "under a mission, is judged again by the same done-condition", %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@observed]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      ended = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :completed} = step(ended)
      assert %{verdict: %{"verdict" => "met"}} = ended = reload(ended)

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)
      assert %{mission_id: mission_id, criteria_lock: "lock-1", verdict: nil} = continuation
      assert mission_id == mission.id

      # Its answer misses the criterion. Its repair turns are its own, so it gets one, and
      # then fails as any run would.
      ScriptedModel.script!([{:text, ~s({"missing": 2})}, {:text, ~s({"missing": 2})}])
      assert {:ok, :queued} = step(continuation)
      assert %{repair_count: 1, verdict: %{"verdict" => "not_met"}} = reload(continuation)
      assert {:ok, :failed} = step(continuation)

      assert %{
               failure_class: :rejected,
               error_code: "criteria_not_met",
               verdict: %{"verdict" => "not_met"}
             } = reload(continuation)

      assert %{status: :completed, verdict: %{"verdict" => "met"}} = reload(ended)
    end

    test "is continued about the same subject, with the same mode and variables",
         %{nurse: nurse} do
      published!()

      clinician =
        Domain.register_clinician!(%{
          name: "SYNTHETIC Dana Reyes",
          license_number: "RN-#{System.unique_integer([:positive])}"
        })

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      about = %{subject_type: "AshAgent.Test.Clinician", subject_id: clinician.id}
      ended = start!(nurse, about)
      assert {:ok, :completed} = step(ended)

      ended =
        Ash.Seed.update!(reload(ended), %{
          tainted?: true,
          correlation_id: "SYNTHETIC-correlation"
        })

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)

      assert Map.take(continuation, [:subject_type, :subject_id, :mode, :variables, :origin]) ==
               Map.take(ended, [:subject_type, :subject_id, :mode, :variables, :origin])

      assert continuation.subject_id == clinician.id
      assert %{tainted?: true, correlation_id: "SYNTHETIC-correlation"} = continuation
    end
  end

  describe "a failed run" do
    test "a run a person rejected is continued", %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@judged]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      ended = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :waiting} = step(ended)
      ended = Domain.decide_run!(reload(ended), :reject, actor: nurse)
      assert %{status: :failed, repair_count: 0} = ended

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)
      assert %{status: :queued, repair_count: 0} = continuation
      assert %{status: :failed, error_code: "verdict_rejected"} = reload(ended)
    end

    test "a run its done-condition failed is continued, with its repair turns again",
         %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@observed]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 2})}, {:text, ~s({"missing": 2})}])
      ended = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :queued} = step(ended)
      assert {:ok, :failed} = step(ended)
      assert %{error_code: "criteria_not_met", repair_count: 1} = reload(ended)

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)
      assert %{status: :queued, repair_count: 0} = continuation

      # It misses the criterion once more, and gets a repair turn of its own before it passes.
      ScriptedModel.script!([{:text, ~s({"missing": 2})}, {:text, ~s({"missing": 0})}])
      assert {:ok, :queued} = step(continuation)
      assert {:ok, :completed} = step(continuation)

      assert %{repair_count: 1, verdict: %{"verdict" => "met"}} = reload(continuation)
      assert %{status: :failed, repair_count: 1} = reload(ended)
    end

    test "a run that used its repair turn and completed is continued", %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@observed]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 2})}, {:text, ~s({"missing": 0})}])
      ended = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :queued} = step(ended)
      assert {:ok, :completed} = step(ended)
      assert %{repair_count: 1} = reload(ended)

      assert %{status: :queued, repair_count: 0} =
               Domain.continue_run!(ended.id, @note, actor: nurse)
    end

    test "a governed call that finished before the run failed is answered with its result",
         %{nurse: nurse} do
      published!()
      ScriptedModel.script!([{:tools, [record_call("call_a", "RN-1")]}])
      ended = start!(nurse)
      assert {:ok, :waiting} = step(ended)
      [row] = invocations(ended)
      {:ok, :succeeded} = AshAgent.Invocation.Executor.execute(Invocation, row.id, machinery())

      # The run fails at its deadline before a step reads the call's result.
      Ash.Seed.update!(reload(ended), %{deadline_at: DateTime.add(DateTime.utc_now(), -60)})
      assert {:ok, :failed} = step(ended)
      assert %{error_code: "deadline_passed"} = reload(ended)
      [row] = invocations(ended)
      assert %{status: :succeeded, result: %{"id" => record_id}} = row

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)

      assert [%{role: :user}, %{role: :assistant}, tool, %{role: :user}] = steps(continuation)
      assert %{role: :tool} = tool
      refute content(tool) =~ "outcome is not known"
      assert Jason.decode!(content(tool)) == Jason.decode!(Jason.encode!(row.result))
      assert content(tool) =~ record_id

      # The model reads the result, and the call is not made again.
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      assert {:ok, :completed} = step(continuation)
      assert [] = invocations(continuation)
      assert length(invocations(ended)) == 1
    end

    test "a call it made and never read is answered as having no known outcome",
         %{nurse: nurse} do
      published!()
      ScriptedModel.script!([{:tools, [record_call("call_a", "RN-1")]}])
      ended = start!(nurse)
      assert {:ok, :waiting} = step(ended)

      ended =
        Ash.Seed.update!(reload(ended), %{
          status: :failed,
          blocked_on: nil,
          failure_class: :timeout,
          error_code: "deadline"
        })

      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)

      assert [%{role: :user}, %{role: :assistant}, %{role: :tool}, %{role: :user}] =
               steps(continuation)

      # The model is asked with the call answered, and the call is not made again.
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      assert {:ok, :completed} = step(continuation)
      assert [] = invocations(continuation)

      assert [request] = ScriptedModel.requests()
      assert [answered] = for(%{role: :tool} = message <- request.messages, do: message)
      assert answered.tool_call_id == "call_a"
      assert Enum.map_join(answered.content, & &1.text) =~ "outcome is not known"
    end
  end

  describe "a continuation and a park" do
    test "a continuation its host parks waits for a person, and resume with a note goes on " <>
           "from the conversation it carries",
         %{nurse: nurse} do
      ended = completed!(nurse)
      continuation = Domain.continue_run!(ended.id, @note, actor: nurse)
      seeded = continuation.step_seq

      # The park ends the step before any model call.
      ScriptedModel.script!([])
      parked = parked!(continuation)

      assert %{
               status: :waiting,
               blocked_on: :needs_person,
               blocked_reason: @park_reason,
               park_count: 1,
               continued_from_id: continued_from,
               step_seq: ^seeded
             } = parked

      assert continued_from == ended.id
      assert ScriptedModel.requests() == []

      # The ended run is final, and the parked continuation is under way: neither is continued.
      assert refusal(Domain.continue_run(continuation.id, @note, actor: nurse)) =~
               "this one is waiting: decide it, or resume it"

      assert refusal(Domain.continue_run(ended.id, @note, actor: nurse)) =~
               "it has been continued already"

      resume_note = "SYNTHETIC: the board's lookup is back; check RN-1 again."

      assert {:ok, %{status: :queued, blocked_on: nil, parked_at: nil, step_seq: resumed_seq}} =
               Domain.resume_run(parked, %{note: resume_note}, actor: nurse)

      assert resumed_seq == seeded + 1

      # The person's note follows the carried conversation and the continuation's own note.
      journal = steps(continuation)
      assert Enum.map(journal, & &1.seq) == Enum.to_list(1..resumed_seq)
      assert [%{role: :user} = continued_note, %{role: :user} = resumed] = Enum.take(journal, -2)
      assert text(continued_note) == @note
      assert text(resumed) == resume_note

      ScriptedModel.script!([{:text, ~s({"missing": 1})}])
      assert {:ok, :completed} = step(continuation)
      assert [request] = ScriptedModel.requests()

      messages =
        request.messages
        |> Enum.reject(&(&1.role == :system))
        |> Enum.map(&{&1.role, Enum.map_join(&1.content, fn c -> c.text end)})

      assert [
               {:user, @input},
               {:assistant, ~s({"missing": 0})},
               {:user, @note},
               {:user, ^resume_note}
             ] =
               messages

      assert %{status: :completed, park_count: 1, output: %{"value" => %{"missing" => 1}}} =
               reload(continuation)

      assert reload(ended).output == %{"value" => %{"missing" => 0}}
    end

    test "a run that failed at its park limit is continued, and its continuation may be " <>
           "parked again",
         %{nurse: nurse} do
      published!()
      run = start!(nurse)
      parked = parked!(run)

      assert refusal(Domain.continue_run(run.id, @note, actor: nurse)) =~
               "this one is waiting: decide it, or resume it"

      # At the cap, the next park fails the run for good.
      for _ <- 2..3 do
        assert {:ok, _} = Domain.resume_run(reload(parked), %{}, actor: nurse)
        parked!(run)
      end

      assert {:ok, _} = Domain.resume_run(reload(run), %{}, actor: nurse)
      park_always()
      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)
      go_on()
      assert %{status: :failed, error_code: "park_limit", park_count: 3} = reload(run)

      continuation = Domain.continue_run!(run.id, @note, actor: nurse)
      assert %{park_count: 0, blocked_on: nil, blocked_reason: nil, parked_at: nil} = continuation

      assert %{park_count: 1, blocked_on: :needs_person} = parked!(continuation)
      assert {:ok, _} = Domain.resume_run(reload(continuation), %{}, actor: nurse)

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      assert {:ok, :completed} = step(continuation)
      assert [request] = ScriptedModel.requests()
      assert text_of(List.last(request.messages)) == @note
    end
  end

  describe "is refused" do
    test "for a run that is queued, running or waiting, and nothing is written",
         %{nurse: nurse} do
      version = published!()
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      queued = start!(nurse)

      assert refusal(Domain.continue_run(queued.id, @note, actor: nurse)) =~
               "only a run that has completed or failed is continued; this one is queued"

      running = Domain.claim_step!(queued, %{}, machinery())
      assert running.status == :running

      assert refusal(Domain.continue_run(running.id, @note, actor: nurse)) =~
               "this one is running"

      mission = version |> mission!([@judged]) |> approved!(nurse)
      waiting = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :waiting} = step(waiting)
      assert %{status: :waiting, blocked_on: :review} = reload(waiting)

      assert refusal(Domain.continue_run(waiting.id, @note, actor: nurse)) =~
               "this one is waiting: decide it, or resume it"

      assert length(runs()) == 2
    end

    test "for a cancelled run", %{nurse: nurse} do
      published!()
      cancelled = nurse |> start!() |> Domain.request_run_cancel!(actor: nurse)

      assert refusal(Domain.continue_run(cancelled.id, @note, actor: nurse)) =~
               "this one is cancelled"
    end

    test "for a run continued already, a second submit included", %{nurse: nurse} do
      ended = completed!(nurse)
      first = Domain.continue_run!(ended.id, @note, actor: nurse)
      before = recorded(ended)

      assert refusal(Domain.continue_run(ended.id, @note, actor: nurse)) =~
               "it has been continued already: continue its latest continuation"

      assert refusal(
               Domain.continue_run(ended.id, @note, %{run_key: "SYNTHETIC-key"}, actor: nurse)
             ) =~
               "continued already"

      assert recorded(ended) == before
      assert length(runs()) == 2

      # Carrying on again is continuing the latest continuation, once it has ended.
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      assert {:ok, :completed} = step(first)
      assert %{continued_from_id: first_id} = Domain.continue_run!(first.id, @note, actor: nurse)
      assert first_id == first.id
    end

    test "for a second continuation that races the first: the identity refuses it",
         %{nurse: nurse} do
      ended = completed!(nurse)
      first = Domain.continue_run!(ended.id, @note, actor: nurse)

      # As a racing create would reach the table, past the check that reads it first.
      error =
        assert_raise Ash.Error.Invalid, fn ->
          first
          |> Map.take([:agent_key, :agent_version_id, :executing_principal, :continued_from_id])
          |> Map.merge(%{
            run_key: "SYNTHETIC-race",
            budget_limit: 1,
            deadline_at: DateTime.utc_now()
          })
          |> then(&Ash.Seed.seed!(Run, &1))
        end

      assert Exception.message(error) =~ "continued already"
    end

    test "with an empty note", %{nurse: nurse} do
      ended = completed!(nurse)

      for note <- [nil, "", "   "] do
        assert refusal(Domain.continue_run(ended.id, note, actor: nurse)) =~ "note"
      end

      assert length(runs()) == 1
    end

    test "for a run that does not exist, or none named", %{nurse: nurse} do
      assert refusal(Domain.continue_run(Ash.UUID.generate(), @note, actor: nurse)) =~
               "no such run"

      assert refusal(Domain.continue_run(nil, @note, actor: nurse)) =~ "run_id"
    end

    test "for anyone but a person acting as themselves", %{nurse: nurse} do
      ended = completed!(nurse)
      bot = %{automation: "SYNTHETIC-bot", for: nurse}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Domain.continue_run(ended.id, @note, actor: bot)

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Run
               |> Ash.Changeset.for_create(:continue, %{run_id: ended.id, note: @note},
                 actor: nurse,
                 context: %{ash_agent: %{run_id: Ash.UUID.generate()}}
               )
               |> Ash.create()

      assert length(runs()) == 1
    end
  end
end

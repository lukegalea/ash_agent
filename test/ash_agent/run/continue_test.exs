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

  defp refusal(result) do
    assert {:error, %Ash.Error.Invalid{} = error} = result
    Exception.message(error)
  end

  describe "a completed run" do
    test "is continued in a new run that carries its conversation and the note",
         %{nurse: nurse} do
      parent = completed!(nurse)
      parent_steps = steps(parent)

      child = Domain.continue_run!(parent.id, @note, actor: nurse)

      assert child.id != parent.id
      assert child.run_key != parent.run_key

      assert %{
               status: :queued,
               continued_from_id: continued_from,
               agent_key: @agent,
               repair_count: 1,
               step_count: 0,
               output: nil,
               verdict: nil,
               input: nil
             } = child

      assert continued_from == parent.id
      assert child.agent_version_id == parent.agent_version_id
      assert child.executing_principal == %{type: :person, id: nurse.id}
      assert Ash.load!(child, :needs_step).needs_step

      # The parent's input, each of its steps, then the note.
      child_steps = steps(child)
      assert [opening | rest] = child_steps
      assert %{seq: 1, role: :user} = opening
      assert text(opening) == @input
      assert {copied, [note]} = Enum.split(rest, length(parent_steps))

      assert Enum.map(copied, &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])) ==
               Enum.map(
                 parent_steps,
                 &Map.take(&1, [:role, :parts, :tool_calls, :prompt_fingerprint])
               )

      assert %{role: :user} = note
      assert text(note) == @note
      assert Enum.map(child_steps, & &1.seq) == Enum.to_list(1..length(child_steps))
      assert child.step_seq == length(child_steps)

      # The model sees the conversation it had, and the note as the latest turn.
      ScriptedModel.script!([{:text, ~s({"missing": 1})}])
      assert {:ok, :completed} = step(child)
      assert [request] = ScriptedModel.requests()

      messages =
        Enum.map(request.messages, &{&1.role, Enum.map_join(&1.content, fn c -> c.text end)})

      assert [{:user, @input}, {:assistant, ~s({"missing": 0})}, {:user, @note} | _] =
               Enum.reject(messages, fn {role, _} -> role == :system end)

      assert reload(child).output == %{"value" => %{"missing" => 1}}
      assert reload(parent).output == %{"value" => %{"missing" => 0}}
    end

    test "leaves the run it continues as it was: row, journal, tool calls and events",
         %{nurse: nurse} do
      published!()

      ScriptedModel.script!([
        {:tools, [record_call("call_a", "RN-1")]},
        {:text, ~s({"missing": 0})}
      ])

      parent = start!(nurse)
      assert {:ok, :waiting} = step(parent)
      [row] = invocations(parent)
      {:ok, :succeeded} = AshAgent.Invocation.Executor.execute(Invocation, row.id, machinery())
      assert {:ok, :completed} = step(parent)

      before = recorded(parent)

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

      child = Domain.continue_run!(parent.id, @note, actor: nurse)

      assert recorded(parent) == before

      # One lineage event: the continuation's own START. Nothing for the run it continues.
      child_id = to_string(child.id)
      assert_received {:lineage, %{"eventType" => "START", "run" => %{"runId" => ^child_id}}}
      refute_received {:lineage, _other}
      refute_received {:verdict, _run_id}

      # The tool call's result is in the copied journal, and nothing is asked for again.
      assert [] = invocations(child)
      assert Enum.count(steps(child), &(&1.role == :tool)) == 1
    end

    test "under a mission, is judged again by the same done-condition", %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@observed]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      parent = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :completed} = step(parent)
      assert %{verdict: %{"verdict" => "met"}} = parent = reload(parent)

      child = Domain.continue_run!(parent.id, @note, actor: nurse)
      assert %{mission_id: mission_id, criteria_lock: "lock-1", verdict: nil} = child
      assert mission_id == mission.id

      # Its answer misses the criterion, and its repair count is already the version's
      # `max_repairs`, so it fails as any run would.
      ScriptedModel.script!([{:text, ~s({"missing": 2})}])
      assert {:ok, :failed} = step(child)

      assert %{
               failure_class: :rejected,
               error_code: "criteria_not_met",
               verdict: %{"verdict" => "not_met"}
             } = reload(child)

      assert %{status: :completed, verdict: %{"verdict" => "met"}} = reload(parent)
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
      parent = start!(nurse, about)
      assert {:ok, :completed} = step(parent)

      parent =
        Ash.Seed.update!(reload(parent), %{
          tainted?: true,
          correlation_id: "SYNTHETIC-correlation"
        })

      child = Domain.continue_run!(parent.id, @note, actor: nurse)

      assert Map.take(child, [:subject_type, :subject_id, :mode, :variables, :origin]) ==
               Map.take(parent, [:subject_type, :subject_id, :mode, :variables, :origin])

      assert child.subject_id == clinician.id
      assert %{tainted?: true, correlation_id: "SYNTHETIC-correlation"} = child
    end
  end

  describe "a failed run" do
    test "a run a person rejected is continued", %{nurse: nurse} do
      version = published!()
      mission = version |> mission!([@judged]) |> approved!(nurse)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      parent = start!(nurse, %{mission_id: mission.id})
      assert {:ok, :waiting} = step(parent)
      parent = Domain.decide_run!(reload(parent), :reject, actor: nurse)
      assert %{status: :failed, repair_count: 0} = parent

      child = Domain.continue_run!(parent.id, @note, actor: nurse)
      assert %{status: :queued, repair_count: 1} = child
      assert %{status: :failed, error_code: "verdict_rejected"} = reload(parent)
    end

    test "a call it made and never read is answered as having no known outcome",
         %{nurse: nurse} do
      published!()
      ScriptedModel.script!([{:tools, [record_call("call_a", "RN-1")]}])
      parent = start!(nurse)
      assert {:ok, :waiting} = step(parent)

      parent =
        Ash.Seed.update!(reload(parent), %{
          status: :failed,
          blocked_on: nil,
          failure_class: :timeout,
          error_code: "deadline"
        })

      child = Domain.continue_run!(parent.id, @note, actor: nurse)

      assert [%{role: :user}, %{role: :assistant}, %{role: :tool}, %{role: :user}] =
               steps(child)

      # The model is asked with the call answered, and the call is not made again.
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      assert {:ok, :completed} = step(child)
      assert [] = invocations(child)

      assert [request] = ScriptedModel.requests()
      assert [answered] = for(%{role: :tool} = message <- request.messages, do: message)
      assert answered.tool_call_id == "call_a"
      assert Enum.map_join(answered.content, & &1.text) =~ "outcome is not known"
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

    test "past the version's max_repairs", %{nurse: nurse} do
      parent = completed!(nurse)
      parent = Ash.Seed.update!(parent, %{repair_count: 1})
      before = recorded(parent)

      assert refusal(Domain.continue_run(parent.id, @note, actor: nurse)) =~
               "it has had 1 of the 1 repair turns its version allows"

      assert recorded(parent) == before
      assert length(runs()) == 1
    end

    test "with an empty note", %{nurse: nurse} do
      parent = completed!(nurse)

      for note <- [nil, "", "   "] do
        assert refusal(Domain.continue_run(parent.id, note, actor: nurse)) =~ "note"
      end

      assert length(runs()) == 1
    end

    test "for a run that does not exist, or none named", %{nurse: nurse} do
      assert refusal(Domain.continue_run(Ash.UUID.generate(), @note, actor: nurse)) =~
               "no such run"

      assert refusal(Domain.continue_run(nil, @note, actor: nurse)) =~ "run_id"
    end

    test "for anyone but a person acting as themselves", %{nurse: nurse} do
      parent = completed!(nurse)
      bot = %{automation: "SYNTHETIC-bot", for: nurse}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Domain.continue_run(parent.id, @note, actor: bot)

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Run
               |> Ash.Changeset.for_create(:continue, %{run_id: parent.id, note: @note},
                 actor: nurse,
                 context: %{ash_agent: %{run_id: Ash.UUID.generate()}}
               )
               |> Ash.create()

      assert length(runs()) == 1
    end
  end
end

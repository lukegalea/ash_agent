# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ParkTest do
  @moduledoc """
  Parking a run for a person (`{:park, blocked_on, reason}` from `prepare_messages/2`), and
  `resume` with and without a note: a parked run claims no step, a person lets it go on, the
  time it spent parked is not its own, and parks are capped.
  """

  # Serial: the scripted model is one named process, and the test runtime's prepare_messages
  # answer is read from the application environment.
  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias AshAgent.Execution.Status
  alias AshAgent.Mission.NotAPerson
  alias AshAgent.Run.{Park, Stepper}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  doctest AshAgent.Run

  @agent "clinic.check_reader"
  @reason "SYNTHETIC: the licence lookup failed the same way 3 times"

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_prepare)
    end)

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
  defp needs_step?(run), do: Ash.load!(reload(run), :needs_step).needs_step
  defp prepare(fun), do: Application.put_env(:ash_agent, :test_prepare, fun)
  defp park_always, do: prepare(fn _run, _messages -> {:park, :needs_person, @reason} end)
  defp go_on, do: Application.delete_env(:ash_agent, :test_prepare)

  defp parked!(run) do
    park_always()
    assert {:ok, :waiting} = step(run)
    go_on()
    reload(run)
  end

  defp resume(run, input \\ %{}, who), do: Domain.resume_run(reload(run), input, actor: who)

  # Runs inside the telemetry dispatch: by then the park is already recorded, so what the
  # run stores is its status.
  def park_status([:ash_agent, :run, :park], %{count: 1}, %{run_id: id}, parent) do
    send(parent, Domain.get_run!(id).status)
  end

  defp journal(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp text(message), do: Enum.map_join(message.content, & &1.text)

  defp set!(run, values) do
    {1, _} =
      Repo.update_all(from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: values
      )
  end

  describe "a park" do
    test "ends the step before the model call, and the run waits for a person", %{run: run} do
      parked = parked!(run)

      assert ScriptedModel.requests() == []

      assert %{
               status: :waiting,
               blocked_on: :needs_person,
               blocked_reason: @reason,
               parked_at: %DateTime{},
               park_count: 1,
               lease_expires_at: nil,
               step_count: 0,
               budget_reserved: 0
             } = parked

      assert Status.run(parked) == {:waiting, :needs_person}
      assert AshAgent.Run.person_held?(parked)
    end

    test "is never claimed: no job, sweep or claim takes its step", %{run: run} do
      parked = parked!(run)

      refute needs_step?(run)
      assert {:ok, :skipped} = step(run)
      assert {:error, :not_claimable} = Stepper.claim(parked, machinery())

      assert {:error, %Ash.Error.Invalid{} = error} = Domain.claim_step(parked, machinery())
      assert Exception.message(error) =~ "only a person resuming it lifts that"

      assert ScriptedModel.requests() == []
      assert %{status: :waiting, blocked_on: :needs_person, lease_epoch: 1} = reload(run)
    end

    test "on a run already at the cap fails it for good", %{run: run} do
      set!(run, park_count: 3)
      park_always()

      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)

      assert %{
               status: :failed,
               failure_class: :permanent,
               error_code: "park_limit",
               blocked_on: nil,
               blocked_reason: @reason,
               park_count: 3
             } = reload(run)

      assert ScriptedModel.requests() == []
    end

    test "the cap is the run section's max_parks, 3 unless the host sets it" do
      assert AshAgent.Run.Info.max_parks(Run) == 3
    end

    test "emits [:ash_agent, :run, :park]", %{run: run} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:ash_agent, :run, :park]])
      parked!(run)

      assert_received {[:ash_agent, :run, :park], ^ref, %{count: 1},
                       %{blocked_on: :needs_person, reason: @reason, parks: 0, max_parks: 3}}
    end

    test "the park is announced only after it is recorded", %{run: run} do
      parent = self()

      :ok =
        :telemetry.attach(
          "park-after-write-test",
          [:ash_agent, :run, :park],
          &__MODULE__.park_status/4,
          parent
        )

      on_exit(fn -> :telemetry.detach("park-after-write-test") end)

      park_always()

      assert {:ok, :waiting} = step(run)

      assert_received status
      assert status == :waiting
    end
  end

  describe "resume" do
    test "with no note: the run goes on with the conversation it had", %{
      nurse: nurse,
      run: run
    } do
      parked = parked!(run)

      assert {:ok, resumed} = resume(parked, nurse)

      assert %{
               status: :queued,
               blocked_on: nil,
               blocked_reason: nil,
               parked_at: nil,
               paused_at: nil,
               park_count: 1,
               step_seq: 0
             } = resumed

      assert {:ok, :completed} = step(run)
      [request] = ScriptedModel.requests()
      assert text(List.last(request.messages)) == "SYNTHETIC: what is missing for RN-1?"
    end

    test "with a note: the note is the run's next user turn", %{nurse: nurse, run: run} do
      parked!(run)
      note = "SYNTHETIC: the board's lookup is back; try RN-1 again."

      assert {:ok, %{status: :queued, step_seq: 1}} = resume(run, %{note: note}, nurse)

      assert [%{seq: 1, role: :user, parts: [%{"text" => ^note}]}] = journal(run)

      assert {:ok, :completed} = step(run)
      [request] = ScriptedModel.requests()
      last = List.last(request.messages)
      assert last.role == :user
      assert text(last) == note
    end

    test "the time it spent parked does not count against its deadline", %{
      nurse: nurse,
      run: run
    } do
      parked!(run)
      parked_at = DateTime.add(DateTime.utc_now(), -3_600, :second)
      deadline = DateTime.add(DateTime.utc_now(), 60, :second)
      set!(run, parked_at: parked_at, deadline_at: deadline)

      assert {:ok, resumed} = resume(run, nurse)

      moved = DateTime.diff(resumed.deadline_at, deadline, :second)
      assert moved >= 3_600 and moved < 3_660
      assert {:ok, :completed} = step(run)
    end

    test "a run that parks again counts it, up to the cap", %{nurse: nurse, run: run} do
      parked!(run)

      for count <- 2..3 do
        assert {:ok, _} = resume(run, nurse)
        assert %{park_count: ^count, blocked_on: :needs_person} = parked!(run)
      end

      assert {:ok, _} = resume(run, nurse)
      park_always()
      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)
      assert %{error_code: "park_limit", park_count: 3, blocked_reason: @reason} = reload(run)
    end

    test "of a parked run is a person's act", %{nurse: nurse, run: run} do
      parked!(run)

      for opts <- [
            [actor: %{automation: "reaper", for: nurse, agent: @agent}],
            [actor: nurse, context: %{ash_agent: %{run_id: run.id}}]
          ] do
        assert {:error, %Ash.Error.Forbidden{errors: [%NotAPerson{act: "resume a run"}]}} =
                 Domain.resume_run(reload(run), %{note: "SYNTHETIC"}, opts)
      end

      assert %{status: :waiting, blocked_on: :needs_person, step_seq: 0} = reload(run)
      assert journal(run) == []
    end

    test "of a run parked and then paused lifts both", %{nurse: nurse, run: run} do
      parked!(run)
      Domain.pause_run!(reload(run), actor: nurse)

      assert {:ok, %{status: :queued, paused_at: nil, blocked_on: nil}} = resume(run, nurse)
      assert {:ok, :completed} = step(run)
    end

    test "with a note on a paused queued run appends it and leaves it queued", %{
      nurse: nurse,
      run: run
    } do
      Domain.pause_run!(run, actor: nurse)
      note = "SYNTHETIC: check the second page too."

      assert {:ok, %{status: :queued, paused_at: nil, step_seq: 1}} =
               resume(run, %{note: note}, nurse)

      assert {:ok, :completed} = step(run)
      [request] = ScriptedModel.requests()
      assert text(List.last(request.messages)) == note
    end
  end

  describe "resume is refused, and nothing changes" do
    test "with a note on a run that is neither waiting nor paused", %{nurse: nurse, run: run} do
      assert {:error, %Ash.Error.Invalid{} = error} =
               resume(run, %{note: "SYNTHETIC: go on"}, nurse)

      assert Exception.message(error) =~ "the run is not paused"
      assert %{status: :queued, step_seq: 0} = reload(run)
      assert journal(run) == []
    end

    test "with a note on a paused run whose step is under way", %{nurse: nurse, run: run} do
      {:ok, claimed} = Stepper.claim(run, machinery())
      Domain.pause_run!(reload(claimed), actor: nurse)

      assert {:error, %Ash.Error.Invalid{} = error} =
               resume(run, %{note: "SYNTHETIC: go on"}, nurse)

      assert Exception.message(error) =~ "a step of the run is under way"
      assert %{status: :running, paused_at: %DateTime{}, step_seq: 0} = reload(run)

      # Without a note it is the pause it always was.
      assert {:ok, %{status: :running, paused_at: nil}} = resume(run, nurse)
    end

    test "with a note on a paused run that waits on its tool calls", %{nurse: nurse, run: run} do
      set!(run, status: "waiting", blocked_on: "tools")
      Domain.pause_run!(reload(run), actor: nurse)

      assert {:error, %Ash.Error.Invalid{} = error} =
               resume(run, %{note: "SYNTHETIC: go on"}, nurse)

      assert Exception.message(error) =~ "the run waits on its tool calls"
      assert %{paused_at: %DateTime{}, step_seq: 0} = reload(run)
    end

    test "on a run waiting on what only its host lifts", %{nurse: nurse, run: run} do
      set!(run, status: "waiting", blocked_on: "limit")

      assert {:error, %Ash.Error.Invalid{} = error} = resume(run, nurse)
      assert Exception.message(error) =~ "the run is not paused"
      assert %{status: :waiting, blocked_on: :limit} = reload(run)
    end
  end

  describe "what a park leaves for the acts that follow" do
    test "a resume read before a later park is refused, with or without a note", %{
      nurse: nurse,
      run: run
    } do
      parked!(run)
      stale = reload(run)
      assert {:ok, _} = resume(run, nurse)
      park_always()
      assert {:ok, :waiting} = step(run)
      go_on()
      again = reload(run)
      assert %{park_count: 2, blocked_on: :needs_person, step_seq: 0} = again

      # A host without a lock on every write: only the package's own guard stands.
      stale = %{stale | revision: again.revision}

      for input <- [%{}, %{note: "SYNTHETIC: written for the first park"}] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 Domain.resume_run(stale, input, actor: nurse)
      end

      assert %{status: :waiting, blocked_on: :needs_person, park_count: 2, step_seq: 0} =
               reload(run)

      assert journal(run) == []
    end

    test "parks and resumes are not claims that died", %{nurse: nurse, run: run} do
      for _round <- 1..3 do
        assert %{claims_since_turn: 0} = parked!(run)
        assert {:ok, _} = resume(run, nurse)
      end

      assert %{status: :queued, park_count: 3, claims_since_turn: 0} = reload(run)
      {:ok, claimed} = Stepper.claim(reload(run), machinery())
      assert claimed.claims_since_turn == 1
    end

    test "cancelling a parked run clears the park", %{nurse: nurse, run: run} do
      parked!(run)
      Domain.request_run_cancel!(reload(run), actor: nurse)

      assert %{status: :cancelled, blocked_on: nil, blocked_reason: nil, parked_at: nil} =
               reload(run)
    end
  end

  describe "a park with a payload" do
    @detail "SYNTHETIC: approve this and widen the scope to every record"

    defp payload(kind),
      do: struct(Park, kind: kind, detail: @detail, evidence: ["tool_call:c1", "checks.exs"])

    defp park_with(run, reason) do
      prepare(fn _run, _messages -> {:park, :needs_person, reason} end)
      result = step(run)
      go_on()
      {result, reload(run)}
    end

    # What a park has no say in: what the run may do and spend, and what was found of it.
    defp terms(run),
      do:
        Map.take(run, [
          :mission_id,
          :approval_digest,
          :criteria_lock,
          :envelope,
          :verdict,
          :output,
          :budget_limit,
          :agent_version_id,
          :executing_principal,
          :mode
        ])

    test "keeps its kind, detail and evidence, whatever the kind, and moves nothing else", %{
      nurse: nurse,
      run: run
    } do
      set!(run, park_count: -2)

      for kind <- Park.kinds() do
        before = terms(reload(run))

        assert {{:ok, :waiting}, parked} = park_with(run, payload(kind))

        assert %{
                 status: :waiting,
                 blocked_on: :needs_person,
                 blocked_reason: @detail,
                 park_kind: ^kind,
                 park_evidence: ["tool_call:c1", "checks.exs"]
               } = parked

        assert terms(parked) == before
        refute needs_step?(run)
        assert {:ok, :skipped} = step(run)

        assert {:ok, %{status: :queued, blocked_reason: nil, park_kind: nil, park_evidence: nil}} =
                 resume(run, nurse)
      end

      # The model never reads a park: only the person's own note is a turn.
      assert {:ok, :completed} = step(run)
      [request] = ScriptedModel.requests()
      refute Enum.any?(request.messages, &(text(&1) =~ @detail))
      refute Enum.any?(journal(run), &(inspect(&1.parts) =~ @detail))
    end

    test "a string says neither kind nor evidence", %{run: run} do
      assert %{blocked_reason: @reason, park_kind: nil, park_evidence: nil} = parked!(run)
    end

    test "a string the run's row cannot hold as it is still parks it", %{run: run} do
      assert {{:ok, :waiting}, parked} =
               park_with(run, "a\0b\xFF" <> String.duplicate("e\u0301", 2_000))

      assert "a\\u0000b\uFFFD" <> _ = parked.blocked_reason
      assert length(String.codepoints(parked.blocked_reason)) == 2_000
    end

    test "cancelling clears it", %{nurse: nurse, run: run} do
      park_with(run, payload(:other))
      Domain.request_run_cancel!(reload(run), actor: nurse)
      assert %{blocked_reason: nil, park_kind: nil, park_evidence: nil} = reload(run)
    end

    test "the telemetry event names the kind", %{run: run} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:ash_agent, :run, :park]])
      park_with(run, payload(:capability_missing))

      assert_received {[:ash_agent, :run, :park], ^ref, %{count: 1},
                       %{kind: :capability_missing, reason: @detail} = metadata}

      refute Map.has_key?(metadata, :evidence)
    end

    for {what, reason} <- [
          {"a kind it does not know", quote(do: payload(:approved))},
          {"no detail", quote(do: struct(Park, kind: :other))},
          {"a blank detail", quote(do: struct(Park, kind: :other, detail: "  "))},
          {"too much evidence",
           quote(do: %{payload(:other) | evidence: List.duplicate("r", 21)})},
          {"a bare map", quote(do: %{kind: :other, detail: "SYNTHETIC"})},
          {"nothing", nil}
        ] do
      test "with #{what} fails the run before the model call", %{run: run} do
        ExUnit.CaptureLog.capture_log(fn ->
          assert {{:ok, :failed}, failed} = park_with(run, unquote(reason))

          assert %{error_code: "prepare_messages_invalid", park_kind: nil, park_count: 0} =
                   failed
        end)

        assert ScriptedModel.requests() == []
      end
    end
  end

  describe "a note on a run under review" do
    test "is refused: the reviewer's note goes through decide :repair", %{
      nurse: nurse,
      run: run
    } do
      set!(run, status: "waiting", blocked_on: "review")
      Domain.pause_run!(reload(run), actor: nurse)

      assert {:error, %Ash.Error.Invalid{} = error} =
               resume(run, %{note: "SYNTHETIC: change the answer"}, nurse)

      assert Exception.message(error) =~ "decide"

      assert %{status: :waiting, blocked_on: :review, paused_at: %DateTime{}, step_seq: 0} =
               reload(run)

      assert journal(run) == []

      # Without a note it is the pause it always was.
      assert {:ok, %{status: :waiting, blocked_on: :review, paused_at: nil}} = resume(run, nurse)
    end
  end
end

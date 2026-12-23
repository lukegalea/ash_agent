# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ReadingTest do
  @moduledoc """
  A reading from facts alone (`AshAgent.Run.Reading`): what each rests on, what is never taken
  for progress, and that a fact nobody could read is said so.
  """

  use ExUnit.Case, async: true

  alias AshAgent.Run.Reading

  @now ~U[2026-01-05 12:00:00.000000Z]
  @limits [recent: 120, pickup: 180, recovery: 180, attempts: 3]

  defp ago(seconds), do: DateTime.add(@now, -seconds)
  defp in_seconds(seconds), do: DateTime.add(@now, seconds)

  # A run whose worker holds it, that recorded a turn a few seconds ago.
  defp run(facts \\ %{}) do
    Map.merge(
      %{
        id: "run",
        agent_key: "clinic.intake",
        status: :running,
        blocked_on: nil,
        paused_at: nil,
        paused_above: nil,
        lease_expires_at: in_seconds(60),
        claims_since_turn: 0,
        started_at: ago(3_600),
        changed_at: ago(5),
        last_turn: %{id: "turn", at: ago(10)},
        last_call: nil,
        calls_changed_at: nil,
        calls: [],
        children: []
      },
      Map.new(facts)
    )
  end

  defp waiting(calls, facts \\ %{}) do
    run(
      Map.merge(
        %{status: :waiting, blocked_on: :tools, lease_expires_at: nil, calls: calls},
        Map.new(facts)
      )
    )
  end

  defp call(status, facts \\ %{}) do
    Map.merge(
      %{
        id: "call",
        target: "clinic.book",
        status: status,
        approved?: false,
        changed_at: ago(5),
        lease_expires_at: nil,
        next_attempt_at: nil,
        deadline_at: nil,
        approval_expires_at: nil,
        resolution_requested_at: nil,
        attempt_count: 0,
        decided_at: nil,
        for_person?: false,
        child_id: nil
      },
      Map.new(facts)
    )
  end

  defp read(facts), do: Reading.read(facts, @now, @limits)

  # The reading, and the code that decided it.
  defp says(facts) do
    reading = read(facts)
    {reading.reading, List.first(Enum.map(reading.reasons, & &1.code))}
  end

  describe "a run at work" do
    test "is moving while it got somewhere lately and its lease holds" do
      reading = read(run())

      assert %{reading: :moving, silent_for: 10, last_progress: %{kind: :turn, id: "turn"}} =
               reading

      assert [%{code: :lease_held, until: until}] = reading.reasons
      assert until == in_seconds(60)
    end

    test "is thinking when it has been silent, however long: silence alone is no stall" do
      for silent <- [121, 3_600, 86_400 * 30] do
        facts = run(last_turn: %{id: "turn", at: ago(silent)})
        assert {:thinking, :lease_held} = says(facts)
        assert read(facts).silent_for == silent
      end
    end

    test "that recorded nothing yet is silent since it was started, and not moving" do
      assert %{reading: :thinking, last_progress: nil, silent_for: 3_600} =
               read(run(last_turn: nil))
    end

    test "takes the later of its last turn and its last call that succeeded" do
      facts = run(last_turn: %{id: "t", at: ago(500)}, last_call: %{id: "c", at: ago(20)})
      assert %{last_progress: %{kind: :call, id: "c"}, silent_for: 20} = read(facts)

      facts = run(last_turn: %{id: "t", at: ago(20)}, last_call: %{id: "c", at: ago(500)})
      assert %{last_progress: %{kind: :turn, id: "t"}, silent_for: 20} = read(facts)
    end

    test "is thinking while a lease that ran out may still be taken back, and stalled after" do
      assert {:thinking, :lease_expired} = says(run(lease_expires_at: ago(180)))

      reading = read(run(lease_expires_at: ago(181)))
      assert reading.reading == :stalled
      assert [%{code: :lease_expired, since: since, limit: 180}] = reading.reasons
      assert since == ago(181)
    end

    test "that is claimed again and again without a turn is stalled, whatever its lease says" do
      assert {:moving, :lease_held} = says(run(claims_since_turn: 3))

      reading = read(run(claims_since_turn: 4))
      assert reading.reading == :stalled

      assert [%{code: :claimed_without_turn, attempts: 4, limit: 3}, %{code: :lease_held}] =
               reading.reasons

      assert {:stalled, :claimed_without_turn} =
               says(run(status: :queued, lease_expires_at: nil, claims_since_turn: 4))
    end
  end

  describe "a queued run" do
    test "is in hand until nobody picked it up in time" do
      queued = %{status: :queued, lease_expires_at: nil}

      assert {:moving, :queued} = says(run(queued))
      assert {:thinking, :queued} = says(run(Map.put(queued, :last_turn, nil)))

      assert {:thinking, :queued} =
               says(run(Map.put(queued, :last_turn, %{id: "t", at: ago(900)})))

      assert {:moving, :queued} = says(run(Map.put(queued, :changed_at, ago(180))))
      assert {:stalled, :queued} = says(run(Map.put(queued, :changed_at, ago(181))))
    end

    test "that a person just resumed, restarted or gave more budget did not get anywhere" do
      # The row was written a second ago, by a person or by a recovery. Nothing was recorded.
      facts =
        run(
          status: :queued,
          lease_expires_at: nil,
          changed_at: ago(1),
          last_turn: %{id: "t", at: ago(7_200)}
        )

      assert %{reading: :thinking, silent_for: 7_200} = read(facts)
    end
  end

  describe "a run that waits on a person" do
    test "says what for" do
      for on <- [:budget, :limit, :review, :needs_person] do
        assert %{reading: :waiting_on_person, reasons: [%{code: :needs_decision, waits_on: ^on}]} =
                 read(waiting([], blocked_on: on))
      end

      assert {:waiting_on_person, :needs_approval} = says(waiting([call(:awaiting_approval)]))
      assert {:waiting_on_person, :needs_answer} = says(waiting([call(:request_info)]))

      assert {:waiting_on_person, :needs_resolution} =
               says(waiting([call(:outcome_unknown, resolution_requested_at: ago(9_000))]))

      assert {:waiting_on_person, :needs_answer} =
               says(
                 waiting([
                   call(:dispatched, for_person?: true, deadline_at: in_seconds(9_000))
                 ])
               )
    end

    test "however long they take, until their time ran out" do
      waits =
        call(:awaiting_approval, changed_at: ago(900_000), approval_expires_at: in_seconds(1))

      assert {:waiting_on_person, :needs_approval} = says(waiting([waits]))

      assert {:thinking, :decided_not_applied} =
               says(waiting([%{waits | approval_expires_at: ago(100)}]))

      assert {:stalled, :decided_not_applied} =
               says(waiting([%{waits | approval_expires_at: ago(181)}]))
    end

    test "is not waiting on them any more once they decided: somebody has to apply it" do
      for status <- [:awaiting_approval, :request_info] do
        assert {:thinking, :decided_not_applied} =
                 says(waiting([call(status, decided_at: ago(60))]))

        assert {:stalled, :decided_not_applied} =
                 says(waiting([call(status, decided_at: ago(181))]))
      end
    end
  end

  describe "a run that waits on its calls" do
    test "an approved call that has not run is said to be that" do
      reading = read(waiting([call(:ready, approved?: true)]))

      assert reading.reading == :thinking
      assert [%{code: :approved_not_run, call: "call", target: "clinic.book"}] = reading.reasons
      assert [%{id: "call", state: :approved_not_run}] = reading.open_calls

      assert {:stalled, :approved_not_run} =
               says(waiting([call(:ready, approved?: true, changed_at: ago(181))]))
    end

    test "a call that is tried again later is in hand until then" do
      later = call(:ready, changed_at: ago(9_000), next_attempt_at: in_seconds(600))
      assert {:thinking, :call_ready} = says(waiting([later]))

      assert {:thinking, :call_ready} = says(waiting([%{later | next_attempt_at: ago(10)}]))
      assert {:stalled, :call_ready} = says(waiting([%{later | next_attempt_at: ago(181)}]))
    end

    test "a call at work rests on its lease" do
      working = call(:executing, lease_expires_at: in_seconds(30))

      assert {:moving, :lease_held} = says(waiting([working]))

      assert {:thinking, :lease_held} =
               says(waiting([working], last_turn: %{id: "t", at: ago(600)}))

      assert {:stalled, :lease_expired} = says(waiting([%{working | lease_expires_at: ago(181)}]))
    end

    test "a call that was handed on is in hand until it was due" do
      handed = call(:dispatched, deadline_at: in_seconds(600))

      assert {:thinking, :handed_on} = says(waiting([handed]))
      assert {:thinking, :deadline_passed} = says(waiting([%{handed | deadline_at: ago(60)}]))
      assert {:stalled, :deadline_passed} = says(waiting([%{handed | deadline_at: ago(181)}]))
    end

    test "an unknown outcome is looked up before a person is asked" do
      assert {:thinking, :outcome_unknown} = says(waiting([call(:outcome_unknown)]))

      assert {:stalled, :outcome_unknown} =
               says(waiting([call(:outcome_unknown, changed_at: ago(181))]))
    end

    test "calls that have all ended should have woken it" do
      assert {:thinking, :calls_ended} = says(waiting([], calls_changed_at: ago(60)))
      assert {:stalled, :calls_ended} = says(waiting([], calls_changed_at: ago(181)))
    end

    test "the worst of several decides, and every one is told" do
      reading =
        read(
          waiting([
            call(:executing, id: "a", lease_expires_at: in_seconds(30)),
            call(:awaiting_approval, id: "b"),
            call(:ready, id: "c", changed_at: ago(600))
          ])
        )

      assert reading.reading == :stalled

      assert [
               %{code: :call_ready, call: "c"},
               %{code: :needs_approval, call: "b"},
               %{code: :lease_held, call: "a"}
             ] = reading.reasons
    end
  end

  describe "a run and its children" do
    defp with_child(child) do
      waiting([call(:dispatched, child_id: "child", deadline_at: in_seconds(3_600))],
        children: [run(Map.merge(%{id: "child"}, Map.new(child)))]
      )
    end

    test "says when the child it waits for is stuck" do
      reading = read(with_child(lease_expires_at: ago(600)))

      assert reading.reading == :stalled
      assert [%{code: :child_stalled, child: "child", call: "call"}] = reading.reasons
      assert reading.stuck == ["child"]
      assert [%{run_id: "child", reading: :stalled}] = reading.children
    end

    test "is as the child it waits for is" do
      assert {:thinking, :child_at_work} = says(with_child(%{}))

      assert {:waiting_on_person, :child_waits} =
               says(with_child(status: :waiting, blocked_on: :budget))

      assert {:waiting_on_person, :child_paused} = says(with_child(paused_at: ago(60)))
      assert {:not_known, :not_known} = says(with_child(lease_expires_at: nil))
      assert {:thinking, :child_ended} = says(with_child(status: :completed))
    end

    test "names a stuck run however far down, and however well it does itself" do
      grandchild = run(id: "grandchild", lease_expires_at: ago(600))
      child = run(id: "child", children: [grandchild])

      assert %{reading: :moving, stuck: ["grandchild"]} = read(run(children: [child]))

      ended = run(status: :completed, children: [grandchild])
      assert %{reading: :completed, stuck: ["grandchild"]} = read(ended)
    end

    test "that it cannot read makes it not known" do
      for children <- [:unknown, []] do
        assert {:not_known, :not_known} = says(%{with_child(%{}) | children: children})
      end
    end
  end

  describe "a paused run" do
    test "is paused, whatever else holds, and tells what still goes on" do
      reading = read(run(paused_at: ago(30), lease_expires_at: ago(600), claims_since_turn: 9))

      assert reading.reading == :paused
      assert [%{code: :paused, since: since}, %{code: :lease_expired}] = reading.reasons
      assert since == ago(30)

      assert %{reading: :paused, reasons: [%{code: :paused}, %{code: :approved_not_run}]} =
               read(waiting([call(:ready, approved?: true)], paused_at: ago(30)))
    end

    test "holds the runs below it, and a queued one is not stalled for it" do
      child = run(id: "child", status: :queued, lease_expires_at: nil, changed_at: ago(9_000))

      assert %{children: [%{reading: :paused, reasons: [%{code: :paused_above, run: "run"}]}]} =
               read(run(paused_at: ago(30), children: [child]))

      assert %{reading: :paused, children: [%{reasons: [%{run: "above"}]}]} =
               read(run(paused_above: "above", children: [child]))
    end
  end

  describe "a run that ended" do
    test "is as its status says, with no silence to speak of" do
      for status <- [:completed, :failed, :cancelled] do
        assert %{reading: ^status, reasons: [], silent_for: nil} =
                 read(run(status: status, lease_expires_at: nil))
      end
    end
  end

  describe "a fact that cannot be read" do
    # Every fact a reading of a run at work, queued or waiting rests on.
    @needs [
      {:running, [:status, :paused_at, :paused_above, :lease_expires_at, :claims_since_turn]},
      {:running, [:last_turn, :last_call]},
      {:queued, [:status, :paused_at, :paused_above, :changed_at, :claims_since_turn]},
      {:waiting, [:blocked_on, :calls, :last_turn]}
    ]

    test "is never taken for a run that moves, missing or withheld" do
      for {status, keys} <- @needs, key <- keys do
        facts =
          if status == :waiting,
            do: waiting([call(:executing, lease_expires_at: in_seconds(30))]),
            else: run(status: status)

        for facts <- [
              Map.delete(facts, key),
              Map.put(facts, key, :unknown),
              Map.put(facts, key, %Ash.ForbiddenField{field: key, type: :attribute}),
              Map.put(facts, key, %Ash.NotLoaded{field: key, type: :attribute})
            ] do
          assert {status, key, read(facts).reading} == {status, key, :not_known}
        end
      end
    end

    test "is named" do
      assert %{reasons: [%{code: :not_known, fact: :lease_expires_at}]} =
               read(run(lease_expires_at: nil))

      assert %{last_progress: :unknown, silent_for: :unknown, reasons: reasons} =
               read(Map.delete(run(), :last_turn))

      assert %{code: :not_known, fact: :last_progress} in reasons
    end

    test "of a call makes the run that waits on it not known" do
      for {status, keys} <- [
            awaiting_approval: [:decided_at, :approval_expires_at],
            request_info: [:decided_at],
            ready: [:next_attempt_at, :changed_at],
            executing: [:lease_expires_at],
            dispatched: [:child_id, :deadline_at, :for_person?],
            outcome_unknown: [:resolution_requested_at, :changed_at]
          ],
          key <- [:status | keys] do
        call = call(status, deadline_at: in_seconds(60), lease_expires_at: in_seconds(60))

        assert {status, key, :not_known} ==
                 {status, key, read(waiting([Map.delete(call, key)])).reading}
      end
    end

    test "does not hide what is known to be worse" do
      facts = run(lease_expires_at: ago(900)) |> Map.delete(:last_turn)
      assert %{reading: :stalled, silent_for: :unknown} = read(facts)
    end

    test "nothing at all is not known, and does not raise" do
      assert %{reading: :not_known, run_id: :unknown, open_calls: :unknown, children: :unknown} =
               read(%{})
    end
  end

  describe "call_state/1" do
    test "only a call that ran is done" do
      for status <- [:ready, :rejected, :stale, :cancelled] do
        assert Reading.call_state(%{status: status, approved?: true}) == :approved_not_run
        assert Reading.call_state(%{status: status, approved?: false}) == :not_run
        assert Reading.call_state(%{status: status}) == :not_known
      end

      assert Reading.call_state(%{status: :executing, approved?: true}) == :running
      assert Reading.call_state(%{status: :succeeded, approved?: true}) == :done
      assert Reading.call_state(%{status: :failed}) == :failed
      assert Reading.call_state(%{status: :dispatched}) == :handed_on
      assert Reading.call_state(%{status: :outcome_unknown}) == :outcome_unknown
      assert Reading.call_state(%{status: :awaiting_approval}) == :awaiting_approval
      assert Reading.call_state(%{status: :request_info}) == :awaiting_answer
      assert Reading.call_state(%{}) == :not_known
    end

    test "knows every status an invocation has" do
      for status <- AshStateMachine.Info.state_machine_all_states(AshAgent.Test.Invocation) do
        refute Reading.call_state(%{status: status, approved?: false}) == :not_known
      end
    end
  end

  test "every limit must be given" do
    for limit <- Keyword.keys(@limits) do
      assert_raise ArgumentError, ~r/#{limit}/, fn ->
        Reading.read(run(), @now, Keyword.delete(@limits, limit))
      end
    end
  end
end

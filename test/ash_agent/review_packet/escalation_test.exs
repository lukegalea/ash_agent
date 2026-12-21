# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacket.EscalationTest do
  use ExUnit.Case, async: true

  alias AshAgent.ReviewPacket.Escalation

  defp event(kind, data \\ nil), do: %{kind: kind, data: data, inserted_at: :t}

  test "an escalation and its timer are one fact" do
    events = [
      event(:task_escalated, %{"key" => "k1", "added" => [1, 2]}),
      event(:timer_fired, %{"timer_kind" => "escalate", "key" => "k1"})
    ]

    assert Escalation.events(events) == [%{at: :t, kind: {:escalated, 2}}]
  end

  test "an escalation on a held task says it was held" do
    events = [event(:task_escalated, %{"held_by" => %{"id" => "u"}, "added" => [1]})]
    assert Escalation.events(events) == [%{at: :t, kind: {:escalated_while_held, 1}}]
  end

  test "a timer with no partner reads as it always did" do
    events = [
      event(:timer_fired, %{"timer_kind" => "escalate"}),
      event(:timer_fired, %{"timer_kind" => "escalate", "handler" => "none"}),
      event(:timer_fired, %{"timer_kind" => "escalate", "handler" => "signal"}),
      event(:timer_fired, %{"timer_kind" => "remind"})
    ]

    assert Enum.map(Escalation.events(events), & &1.kind) ==
             [:escalated, :reached_nobody, :signalled]
  end

  test "claims and decisions show only when made on escalation authority" do
    events = [
      event(:task_claimed, %{"authority" => "escalation"}),
      event(:task_completed, %{"authority" => "escalation"}),
      event(:task_claimed, %{"authority" => "assignment"}),
      event(:task_completed)
    ]

    assert Enum.map(Escalation.events(events), & &1.kind) ==
             [:claimed_on_escalation, :decided_on_escalation]
  end

  test "failures and undelivered notices" do
    events = [
      event(:escalation_reached_nobody),
      event(:escalation_failed, %{"timer_kind" => "escalate"}),
      event(:notice_undelivered, %{"notice" => "escalated"}),
      event(:notice_failed, %{"notice" => "escalated"}),
      event(:notice_failed, %{"notice" => "other"})
    ]

    assert Enum.map(Escalation.events(events), & &1.kind) ==
             [:reached_nobody, :failed, :not_delivered, :notice_failed]
  end

  test "questions pair each request for information with the next answer" do
    tasks = [
      %{
        node_id: "approve",
        status: :completed,
        outcome: "request_info",
        comment: "why?",
        updated_at: 1,
        decided_by_id: "a",
        due_at: nil
      },
      %{
        node_id: "info",
        status: :completed,
        outcome: nil,
        comment: "because",
        updated_at: 2,
        decided_by_id: nil,
        due_at: 9
      },
      %{
        node_id: "approve",
        status: :open,
        outcome: nil,
        comment: nil,
        updated_at: 3,
        decided_by_id: nil,
        due_at: nil
      }
    ]

    assert Escalation.questions(tasks, "approve") == [
             %{
               question: "why?",
               asked_at: 1,
               asked_by_id: "a",
               answer: "because",
               answered_at: 2,
               due_at: 9
             }
           ]
  end
end

# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacketTest do
  use ExUnit.Case, async: true

  alias AshAgent.ReviewPacket

  @invocation %{
    preconditions: [],
    run_id: nil,
    process_instance_id: nil,
    parent_invocation_id: nil
  }
  @sources [:evaluation, :source]

  defp reports(overrides \\ []) do
    for name <- @sources do
      %{source: name, status: Keyword.get(overrides, name, :complete)}
    end
  end

  test "the sections are listed in the order a reviewer reads them" do
    assert ReviewPacket.sections() ==
             [
               :target,
               :reason,
               :arguments,
               :edits,
               :digest,
               :currency,
               :evidence,
               :decisions,
               :due,
               :escalation,
               :questions
             ]
  end

  describe "currency/2" do
    test "a stale row says why" do
      assert ReviewPacket.currency(%{status: :stale, error_code: "edit_set_changed"}, & &1) ==
               {:stale, "edit_set_changed"}

      assert ReviewPacket.currency(%{status: :stale, error_code: nil}, & &1) == {:stale, :unknown}
    end

    test "a pending row with a bound digest is current unless the check says otherwise" do
      row = %{status: :awaiting_approval, approval_digest: "abc"}
      assert ReviewPacket.currency(row, fn _ -> nil end) == {:current, nil}
      assert ReviewPacket.currency(row, fn _ -> "args_changed" end) == {:stale, "args_changed"}
    end

    test "nothing bound is unknown, a raising check is unknown, a decided row is decided" do
      assert ReviewPacket.currency(%{status: :request_info, approval_digest: ""}, & &1) ==
               {:unknown, :unbound}

      row = %{status: :awaiting_approval, approval_digest: "abc"}
      assert ReviewPacket.currency(row, fn _ -> raise "boom" end) == {:unknown, :unchecked}
      assert ReviewPacket.currency(%{status: :succeeded}, & &1) == {:decided, :succeeded}
      assert ReviewPacket.currency(nil, & &1) == {:unknown, :unreadable}
    end
  end

  describe "decisions/2 and evidence/3" do
    defp decision do
      %{
        kind: :decision,
        source: :evaluation,
        source_ref: "evaluation:1",
        definition_ref: "route@2",
        summary: "routed",
        status: :succeeded
      }
    end

    test "read whole and empty: none was evaluated" do
      assert ReviewPacket.decisions({:ok, [], reports()}, @sources) == {:ok, []}
    end

    test "read whole: the decisions, without their contents" do
      assert ReviewPacket.decisions({:ok, [decision()], reports()}, @sources) ==
               {:ok, [%{definition_ref: "route@2", summary: "routed", status: :succeeded}]}
    end

    test "a source that failed or is missing makes the section incomplete, never empty" do
      assert ReviewPacket.decisions({:ok, [], reports(evaluation: :failed)}, @sources) ==
               {:incomplete, [], {:unread, [:evaluation]}}

      assert ReviewPacket.decisions({:ok, [], [%{source: :source, status: :complete}]}, @sources) ==
               {:incomplete, [], {:unread, [:evaluation]}}

      assert ReviewPacket.decisions({:unknown, :no_correlation}, @sources) ==
               {:incomplete, [], :no_correlation}
    end

    test "evidence names the subject's version and an agent's version" do
      invocation = %{
        @invocation
        | preconditions: [
            %{"resource" => "Clinic.Patient", "id" => "p1", "version_number" => 3},
            %{"agent" => "intake", "version" => 2, "resource" => "Clinic.Run", "id" => "r1"}
          ]
      }

      assert ReviewPacket.evidence(invocation, {:ok, [], reports()}, @sources) ==
               {:ok, ["Patient:p1@3", "agent:intake@2"]}
    end

    test "evidence cites held parents and observations only where the trace holds them" do
      invocation = %{@invocation | run_id: "r1", parent_invocation_id: "i0"}

      entries = [
        %{kind: :observation, source: :judgment, source_ref: "judgment:9"},
        %{kind: :observation, source: :other, source_ref: "other:1"},
        %{kind: :observation, source: :case_result, source_ref: "run:r1"}
      ]

      assert ReviewPacket.evidence(invocation, {:ok, entries, reports()}, @sources) ==
               {:ok, ["run:r1", "judgment:9", "run:r1"]}
    end

    test "evidence from an unread trace is incomplete" do
      assert ReviewPacket.evidence(@invocation, {:unknown, :unread}, @sources) ==
               {:incomplete, [], :unread}

      assert ReviewPacket.evidence(@invocation, {:ok, [], reports(source: :more)}, @sources) ==
               {:incomplete, [], {:unread, [:source]}}
    end
  end

  test "due and unreadable sections" do
    task = %{due_at: ~U[2026-01-01 00:00:00Z]}

    assert ReviewPacket.due(task, %{approval_expires_at: :later}) ==
             %{due_at: task.due_at, expires_at: :later}

    assert ReviewPacket.unreadable(:due, task) == %{due_at: task.due_at, expires_at: nil}
    assert ReviewPacket.unreadable(:currency, task) == {:unknown, :unreadable}
    assert ReviewPacket.unreadable(:edits, task) == :unreadable
  end

  test "target names the action, or says it does not resolve" do
    invocation = %{target: "Clinic.Patient.discharge", effects: %{kind: :write}}

    assert ReviewPacket.target(
             invocation,
             {:ok, %{resource: Clinic, action: %{name: :discharge}}}
           ) ==
             %{
               name: "Clinic.Patient.discharge",
               resource: Clinic,
               action: :discharge,
               effect: %{kind: :write}
             }

    assert ReviewPacket.target(invocation, {:error, :gone}) ==
             %{name: invocation.target, resource: nil, action: nil, effect: %{kind: :write}}
  end

  test "sensitive_inputs/1 of a target that does not resolve is everything" do
    assert ReviewPacket.sensitive_inputs("No.Such.Action") == :all
  end
end

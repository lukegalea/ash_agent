# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.EvidenceFragmentTest do
  use AshAgent.DataCase, async: false

  alias AshAgent.Test.Domain

  @run_id "0193a000-0000-7000-8000-000000000001"

  describe "AshAgent.Evidence" do
    test "a row keeps the checks and the tree it was gathered on" do
      row =
        Domain.record_evidence!(%{
          run_id: @run_id,
          checks: [%{"name" => "compile", "passed" => true, "environment" => "test"}],
          tree: %{"sha" => "abc"}
        })

      assert row.run_id == @run_id
      assert [%{"name" => "compile"}] = row.checks
      assert row.tree == %{"sha" => "abc"}
      assert row.recorded_at
    end

    test "a row with no tree is kept as one with none" do
      row = Domain.record_evidence!(%{run_id: @run_id, checks: []})
      assert row.tree == nil
    end

    test "a run decided again has the newest row as its latest, and keeps the earlier one" do
      now = DateTime.utc_now()

      seed = fn name, at ->
        Ash.Seed.seed!(AshAgent.Test.Evidence, %{
          run_id: @run_id,
          checks: [%{"name" => name}],
          recorded_at: at
        })
      end

      first = seed.("a", DateTime.add(now, -60))
      second = seed.("b", now)
      _other = Domain.record_evidence!(%{run_id: Ash.UUID.generate(), checks: []})

      assert [latest] = Domain.latest_evidence!(@run_id)
      assert latest.id == second.id
      refute latest.id == first.id
      assert length(Ash.read!(AshAgent.Test.Evidence)) == 3
    end

    test "has no update and no destroy" do
      actions = AshAgent.Test.Evidence |> Ash.Resource.Info.actions() |> Enum.map(& &1.type)
      assert Enum.sort(actions) == [:create, :read, :read]
    end
  end

  describe "AshAgent.Span" do
    test "records a span and reads a trace in the order its spans started" do
      trace = String.duplicate("a", 32)

      span = fn name, start ->
        %{
          trace_id: trace,
          span_id: String.duplicate("b", 16),
          name: name,
          start_us: start,
          end_us: start + 5
        }
      end

      Domain.record_span!(span.("second", 20))
      Domain.record_span!(span.("first", 10))

      Domain.record_span!(%{
        span.("elsewhere", 1)
        | trace_id: String.duplicate("c", 32)
      })

      assert ["first", "second"] = Domain.list_spans_of_trace!(trace) |> Enum.map(& &1.name)

      assert Enum.all?(
               Domain.list_spans_of_trace!(trace),
               &(&1.status == :ok and &1.kind == :internal)
             )
    end

    test "refuses an id of the wrong length" do
      assert {:error, _} =
               Domain.record_span(%{
                 trace_id: "short-is-fine",
                 span_id: String.duplicate("b", 17),
                 name: "x",
                 start_us: 1,
                 end_us: 2
               })
    end
  end
end

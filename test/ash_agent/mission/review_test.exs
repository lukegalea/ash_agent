# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.ReviewTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Mission.Review

  @approver %{"type" => "person", "id" => "approver"}
  @reviewer %{"type" => "person", "id" => "reviewer"}

  @mission %{
    status: :approved,
    approved_by: @approver,
    criteria_lock: "lock-1",
    criteria: [
      %{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC: it reads the file."},
      %{"id" => "AC-2", "version" => 2, "wording" => "SYNTHETIC: it is courteous."}
    ]
  }

  defp review(decision, more \\ %{}),
    do: Map.merge(%{"criterion" => "AC-1", "decision" => decision, "by" => @reviewer}, more)

  defp waiver(reason \\ "SYNTHETIC: checked by hand"), do: review("waive", %{"reason" => reason})

  defp stored(mission \\ @mission, opts) do
    mission
    |> Review.binding("AC-1", opts)
    |> Map.merge(%{"criterion" => "AC-1", "decision" => "accept"})
  end

  describe "accepting" do
    test "a met criterion, and one that waits for a person" do
      assert :ok = Review.check(review("accept"), @mission, "met")
      assert :ok = Review.check(review("accept"), @mission, "review")
    end

    test "is refused on what is not known, out of date, not met or retired" do
      assert {:refused, "AC-1 is not known: it can only be waived, not accepted"} =
               Review.check(review("accept"), @mission, "unknown")

      assert {:refused, "AC-1 is not known: it can only be waived, not accepted"} =
               Review.check(review("accept"), @mission, "stale")

      assert {:refused, "AC-1 is not met: it cannot be accepted"} =
               Review.check(review("accept"), @mission, "not_met")

      assert {:refused, "AC-1 is retired: it no longer counts"} =
               Review.check(review("accept"), @mission, "retired")
    end
  end

  describe "waiving" do
    test "an unknown or out-of-date criterion, with a written reason" do
      assert :ok = Review.check(waiver(), @mission, "unknown")
      assert :ok = Review.check(waiver(), @mission, "stale")
    end

    test "is refused without a written reason" do
      for reason <- [nil, "", "   "] do
        assert {:refused, "a waiver needs a written reason"} =
                 Review.check(waiver(reason), @mission, "unknown")
      end
    end

    test "is refused on a criterion that is not met" do
      assert {:refused, "AC-1 is not met: a waiver cannot be applied to not met"} =
               Review.check(waiver(), @mission, "not_met")
    end

    test "is refused on one that is met, waits for a person, or is retired" do
      assert {:refused, "AC-1 is met: there is nothing to waive"} =
               Review.check(waiver(), @mission, "met")

      assert {:refused, "AC-1 waits for a person to decide: accept it instead of waiving it"} =
               Review.check(waiver(), @mission, "review")

      assert {:refused, "AC-1 is retired: it no longer counts"} =
               Review.check(waiver(), @mission, "retired")
    end
  end

  describe "who reviews" do
    test "never the person who approved the mission" do
      assert {:refused, "the person who approved the mission may not review its criteria"} =
               Review.check(review("accept", %{"by" => @approver}), @mission, "met")
    end

    test "only a person" do
      automation = %{"type" => "automation", "id" => "nightly"}

      assert {:refused, "only a person may review a criterion"} =
               Review.check(review("accept", %{"by" => automation}), @mission, "met")

      assert {:refused, "only a person may review a criterion"} =
               Review.check(review("accept", %{"by" => nil}), @mission, "met")
    end

    test "only on an approved mission" do
      assert {:refused, "the mission is not approved, so it has nothing to review"} =
               Review.check(review("accept"), %{@mission | status: :draft}, "met")
    end
  end

  test "a criterion the mission does not have, and a decision that is neither, are refused" do
    assert {:refused, ~s("AC-9" is not a criterion of this mission)} =
             Review.check(review("accept", %{"criterion" => "AC-9"}), @mission, "met")

    assert {:refused, "a review accepts or waives a criterion"} =
             Review.check(review("approve"), @mission, "met")
  end

  test "a criterion is reviewed once, and again once its review has lapsed" do
    current = stored(outcome: "met", run_id: "run-1")

    assert {:refused, "AC-1 is already reviewed"} =
             Review.check(review("accept"), @mission, "met", reviews: [current], run_id: "run-1")

    assert :ok =
             Review.check(review("accept"), @mission, "met", reviews: [current], run_id: "run-2")
  end

  describe "a review lapses" do
    setup do
      %{review: stored(outcome: "met", run_id: "run-1")}
    end

    test "not while what it was made on holds", %{review: review} do
      refute Review.lapsed?(review, @mission, "run-1")
      # No run is judged yet: the review made on the last one stands.
      refute Review.lapsed?(review, @mission, nil)
    end

    test "when the mission's criteria lock changes", %{review: review} do
      assert Review.lapsed?(review, %{@mission | criteria_lock: "lock-2"}, "run-1")
    end

    test "when the criterion's version changes, or it is gone", %{review: review} do
      [first, second] = @mission.criteria

      assert Review.lapsed?(
               review,
               %{@mission | criteria: [%{first | "version" => 2}, second]},
               "run-1"
             )

      assert Review.lapsed?(review, %{@mission | criteria: [second]}, "run-1")
    end

    test "when a later run is judged", %{review: review} do
      assert Review.lapsed?(review, @mission, "run-2")
    end

    test "with atom keys, as a host's row has them", %{review: review} do
      row = Map.new(review, fn {k, v} -> {String.to_existing_atom(k), v} end)
      refute Review.lapsed?(row, @mission, "run-1")
      assert Review.lapsed?(row, @mission, "run-2")
    end
  end

  test "binding stamps what the review was made on" do
    assert %{
             "criteria_lock" => "lock-1",
             "criterion_version" => 1,
             "run_id" => "run-1",
             "outcome" => "met"
           } = Review.binding(@mission, "AC-1", outcome: "met", run_id: "run-1")
  end

  describe "what a criterion counts as" do
    test "an accepted one is met, a waived one is waived and never met" do
      assert Review.counts_as("met", %{"decision" => "accept"}) == "met"
      assert Review.counts_as("review", %{decision: :accept}) == "met"
      assert Review.counts_as("unknown", %{"decision" => "waive"}) == "waived"
      assert Review.counts_as("stale", %{decision: :waive}) == "waived"
    end

    test "without a review, or with one that does not fit the outcome, it is its outcome" do
      assert Review.counts_as("unknown", nil) == "unknown"
      assert Review.counts_as("unknown", %{"decision" => "accept"}) == "unknown"
      assert Review.counts_as("not_met", %{"decision" => "waive"}) == "not_met"
    end
  end
end

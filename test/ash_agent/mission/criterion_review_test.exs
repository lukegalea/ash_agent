# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.CriterionReviewTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  alias AshAgent.Mission.{Approval, Review}
  alias AshAgent.Test.{Agents.CheckReader, Domain}

  @agent "clinic.check_reader"

  @criterion %{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC: it reads the file."}

  setup do
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})

    mission =
      Domain.define_mission!(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: [@criterion],
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id,
          max_tool_calls: 4
        },
        actor: %{id: "author"}
      )

    approver = %{id: "approver-#{System.unique_integer([:positive])}"}
    mission = Domain.approve_mission!(mission, Approval.digest(mission), actor: approver)
    %{mission: mission, approver: approver, reviewer: %{id: "reviewer"}}
  end

  defp review(mission, actor, decision, outcome, more \\ %{}) do
    AshAgent.Test.CriterionReview
    |> Ash.Changeset.for_create(
      :review,
      Map.merge(%{mission_id: mission.id, criterion: "AC-1", decision: decision}, more),
      actor: actor,
      context: %{outcome: outcome, run_id: "00000000-0000-0000-0000-000000000001"}
    )
    |> Ash.create()
  end

  defp refusal({:error, %Ash.Error.Invalid{errors: [%{message: message}]}}), do: message

  test "an accepted criterion is stored with who reviewed it and what it was made on", ctx do
    assert {:ok, review} = review(ctx.mission, ctx.reviewer, :accept, "met")

    assert review.decision == :accept
    assert review.outcome == "met"
    assert review.criteria_lock == "lock-1"
    assert review.criterion_version == 1
    assert review.reviewed_by == %{"type" => "person", "id" => "reviewer"}
    assert %DateTime{} = review.reviewed_at
    assert Review.counts_as(review.outcome, review) == "met"
  end

  test "a waiver keeps its reason, and counts as waived", ctx do
    assert {:ok, review} =
             review(ctx.mission, ctx.reviewer, :waive, "unknown", %{
               reason: "SYNTHETIC: checked by hand"
             })

    assert review.reason == "SYNTHETIC: checked by hand"
    assert Review.counts_as(review.outcome, review) == "waived"
  end

  test "the rules refuse before anything is written", ctx do
    assert review(ctx.mission, ctx.reviewer, :waive, "unknown") |> refusal() ==
             "a waiver needs a written reason"

    assert review(ctx.mission, ctx.reviewer, :accept, "unknown") |> refusal() ==
             "AC-1 is not known: it can only be waived, not accepted"

    assert review(ctx.mission, ctx.approver, :accept, "met") |> refusal() ==
             "the person who approved the mission may not review its criteria"

    assert Domain.list_criterion_reviews!() == []
  end

  test "a second review of the same criterion is refused while the first holds", ctx do
    assert {:ok, _first} = review(ctx.mission, ctx.reviewer, :accept, "met")

    assert review(ctx.mission, %{id: "another"}, :accept, "met") |> refusal() ==
             "AC-1 is already reviewed"
  end
end

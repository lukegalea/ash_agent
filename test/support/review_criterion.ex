# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ReviewCriterion do
  @moduledoc """
  How the test host stamps a review: it locks the mission, takes the criterion's outcome
  and judged run from the changeset's context (`outcome`, `run_id`), where a real host reads
  them from its own reading of the mission, and checks the review with
  `AshAgent.Mission.Review.check/4` before it is written.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.Mission.Review
  alias AshAgent.Test.{CriterionReview, ExecutionIdentity, Mission}

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, &stamp(&1, context))
  end

  defp stamp(changeset, context) do
    mission_id = Ash.Changeset.get_attribute(changeset, :mission_id)
    criterion = Ash.Changeset.get_attribute(changeset, :criterion)
    outcome = changeset.context[:outcome]
    run_id = changeset.context[:run_id]

    mission =
      Mission
      |> Ash.Query.filter(id == ^mission_id)
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one!(authorize?: false)

    {:ok, principal} = ExecutionIdentity.principal_for(context.actor, %{})
    by = AshAgent.Digest.canonical(principal)

    reviews =
      CriterionReview
      |> Ash.Query.filter(mission_id == ^mission_id and criterion == ^criterion)
      |> Ash.read!(authorize?: false)

    review = %{
      "criterion" => criterion,
      "decision" => to_string(Ash.Changeset.get_attribute(changeset, :decision)),
      "reason" => Ash.Changeset.get_attribute(changeset, :reason),
      "by" => by
    }

    case mission && Review.check(review, mission, outcome, reviews: reviews, run_id: run_id) do
      nil ->
        Ash.Changeset.add_error(changeset, field: :mission_id, message: "no such mission")

      :ok ->
        mission
        |> Review.binding(criterion, outcome: outcome, run_id: run_id)
        |> Enum.reduce(changeset, fn {key, value}, acc ->
          Ash.Changeset.force_change_attribute(acc, String.to_existing_atom(key), value)
        end)
        |> Ash.Changeset.force_change_attribute(:reviewed_by, by)

      {:refused, reason} ->
        Ash.Changeset.add_error(changeset, field: :criterion, message: reason)
    end
  end
end

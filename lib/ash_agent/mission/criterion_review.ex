# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.CriterionReview do
  @moduledoc """
  A Spark fragment for a person's review of one criterion of a mission: accepted, or waived
  with a reason (`AshAgent.Mission.Review` holds the rules).

      defmodule MyClinic.Execution.CriterionReview do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Mission.CriterionReview]

        postgres do
          table "agent_criterion_reviews"
          repo MyClinic.Repo
        end

        changes do
          change MyClinic.Execution.Changes.ReviewCriterion, on: [:create]
        end
      end

  ## What a review holds

  | Field | Content |
  |---|---|
  | what | `mission_id`, `criterion` (the criterion's `"id"`), `decision` (`:accept` or `:waive`) and `reason` (required to waive) |
  | who | `reviewed_by`: the reviewer's principal (`AshAgent.ExecutionIdentity`), with string keys, and `reviewed_at` |
  | what it was made on | `outcome` (what was known of the criterion, `AshAgent.Mission.Review.outcomes/0`), `criteria_lock`, `criterion_version` and `run_id` (`AshAgent.Mission.Review.binding/3`) |

  `review` accepts what the person says: the mission, the criterion, the decision and the
  reason. Everything else is the host's to stamp, in a change of its own, after
  `AshAgent.Mission.Review.check/4` has passed: only the host knows the criterion's
  outcome, who the actor's principal is, and which reviews are already stored. Lock the
  mission's row in that change, so two reviews of one criterion cannot both pass.

  Append-only: there is no update or destroy. A review that should no longer hold lapses
  (`AshAgent.Mission.Review.lapsed?/3`).

  ## What the fragment does not declare

  A relationship to the host's mission resource (declare it with `define_attribute? false`),
  tenancy, ownership, policies (who may review is the host's decision), audit and the
  `postgres` block.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :review do
      description "A person accepts a criterion of a mission, or waives it with a reason."
      accept [:mission_id, :criterion, :decision, :reason]
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :mission_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :criterion, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
      description "The criterion's id in the mission."
    end

    attribute :decision, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:accept, :waive]
    end

    attribute :reason, :string do
      public? true
      constraints max_length: 2000
      description "Why: required to waive (`AshAgent.Mission.Review`)."
    end

    attribute :outcome, :string do
      allow_nil? false
      public? true
      writable? false
      constraints max_length: 32
      description "What was known of the criterion when it was reviewed."
    end

    attribute :criteria_lock, :string do
      public? true
      writable? false
      constraints max_length: 128
      description "The mission's criteria lock the review was made on."
    end

    attribute :criterion_version, :integer do
      public? true
      writable? false
      description "The criterion's version the review was made on."
    end

    attribute :run_id, :uuid do
      public? true
      writable? false
      description "The run whose verdict the review was made on; nil when none was judged."
    end

    attribute :reviewed_by, :map do
      allow_nil? false
      public? true
      writable? false

      description "The reviewer: their principal (`AshAgent.ExecutionIdentity`), with string keys."
    end

    create_timestamp :reviewed_at, public?: true
  end
end

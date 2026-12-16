# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.CriterionReview do
  @moduledoc """
  The test host's criterion review: the `AshAgent.Mission.CriterionReview` fragment on a
  plain `Ash.Resource` over Postgres, stamped by `AshAgent.Test.ReviewCriterion`.
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Mission.CriterionReview]

  postgres do
    table "agent_criterion_reviews"
    repo AshAgent.Test.Repo
  end

  changes do
    change AshAgent.Test.ReviewCriterion, on: [:create]
  end
end

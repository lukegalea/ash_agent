# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Readings.Step do
  @moduledoc "The journal of `AshAgent.Test.Readings.Run`, readable where `visible?`."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [AshAgent.Step]

  postgres do
    table "readings_steps"
    repo AshAgent.Test.Repo
  end

  attributes do
    create_timestamp :created_on, public?: true
    update_timestamp :modified_on, public?: true
    attribute :visible?, :boolean, allow_nil?: false, default: true, public?: true
  end

  policies do
    policy action_type(:read) do
      authorize_if expr(visible? == true)
    end
  end
end

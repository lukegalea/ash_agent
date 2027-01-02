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
    # Who may write is not what these hosts are for.
    policy action_type([:create, :update, :action]) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(visible? == true)
    end
  end

  # A `:clerk` reads the row and not this field of it, and a `:without_<field>` not that one.
  field_policies do
    field_policy :parts do
      forbid_if actor_attribute_equals(:role, :clerk)
      authorize_if always()
    end

    field_policy :seq do
      forbid_if actor_attribute_equals(:role, :without_seq)
      authorize_if always()
    end

    field_policy :prompt_fingerprint do
      forbid_if actor_attribute_equals(:role, :without_prompt_fingerprint)
      authorize_if always()
    end

    field_policy :* do
      authorize_if always()
    end
  end
end

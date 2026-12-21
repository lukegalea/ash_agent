# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Readings.Task do
  @moduledoc "The task a call waits on for a person's decision, as a host might hold it."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table "readings_tasks"
    repo AshAgent.Test.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :status, :atom, allow_nil?: false, public?: true, default: :open
    create_timestamp :created_at
    attribute :updated_at, :utc_datetime_usec, public?: true
  end

  actions do
    defaults [:read]
  end
end

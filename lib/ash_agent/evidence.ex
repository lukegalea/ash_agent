# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Evidence do
  @moduledoc """
  A Spark fragment for the evidence a run's done-condition read: one row each time it gathered
  it, so a reader can point at it, and it is still there after a restart.

      defmodule MyClinic.Execution.Evidence do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Evidence]

        postgres do
          table "agent_evidence"
          repo MyClinic.Repo
        end
      end

  ## What a row holds

    * `run_id`, and `mission_id` when the run works under a mission;
    * `checks`: the checks that ran, each a map the host stamped with what it can state about
      where it ran (for example an `environment` and a `name`). The package does not read them;
    * `tree`: the code tree the checks ran on, a map the host defines (a tree SHA and what names
      it), or nil when no tree names the code they ran on, such as a worktree with uncommitted
      change. A row with no tree can be shown as read and never as attested to a revision;
    * `recorded_at`, when it was gathered.

  A run that is decided again records another row. The latest by `recorded_at` is the one the
  run was decided on (`latest_for_run`), and the earlier ones stay as what it was decided on
  before.

  ## Actions

    * `record` (create): adds a row.
    * `latest_for_run` (read, takes `run_id`): the newest row of one run, as a list of at most one.

  There is no update and no destroy.

  ## What the fragment does not declare

  Tenancy, ownership, policies, relationships, the `postgres` block and an index on `run_id`.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :record do
      description "Write the evidence a run was read on."
      accept [:run_id, :mission_id, :checks, :tree]
    end

    read :latest_for_run do
      description "The newest evidence of one run."

      argument :run_id, :uuid, allow_nil?: false
      filter expr(run_id == ^arg(:run_id))
      prepare build(sort: [recorded_at: :desc], limit: 1)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :run_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :mission_id, :uuid, public?: true
    attribute :checks, {:array, :map}, public?: true, allow_nil?: false, default: []
    attribute :tree, :map, public?: true

    create_timestamp :recorded_at, public?: true
  end
end
